use std::{
    env,
    ffi::{c_char, CString},
    fs,
    io::{self, Read, Write},
    net::{Ipv4Addr, TcpListener, TcpStream},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const MAX_JOB: u64 = 64 * 1024 * 1024;

extern "C" {
    fn bridge_native_send(
        address: *const c_char,
        fallback: u8,
        window: u8,
        bytes: *const u8,
        length: usize,
        used_channel: *mut u8,
    ) -> i32;
    fn bridge_list_paired();
    fn bridge_probe_spp(address: *const c_char) -> u8;
}

#[derive(Debug, PartialEq, Eq)]
struct Config {
    address: String,
    port: u16,
    fallback: u8,
    window: u8,
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

fn normalize_address(s: &str) -> io::Result<String> {
    let normalized = s.replace(':', "-").to_ascii_uppercase();
    let parts: Vec<_> = normalized.split('-').collect();
    if parts.len() != 6
        || parts
            .iter()
            .any(|p| p.len() != 2 || !p.bytes().all(|b| b.is_ascii_hexdigit()))
    {
        return Err(invalid("device_address must contain six hexadecimal bytes"));
    }
    Ok(normalized)
}

impl Config {
    fn parse(s: &str) -> io::Result<Self> {
        let mut address = None;
        let mut port = 19101;
        let mut fallback = 0;
        let mut window = 8;
        let mut keys = std::collections::HashSet::new();
        for line in s.lines() {
            let line = line.split('#').next().unwrap_or("").trim();
            if line.is_empty() {
                continue;
            }
            let (key, value) = line
                .split_once('=')
                .ok_or_else(|| invalid("expected key=value"))?;
            let (key, value) = (key.trim(), value.trim());
            if !keys.insert(key) {
                return Err(invalid("duplicate configuration key"));
            }
            match key {
                "device_address" => address = Some(normalize_address(value)?),
                "listen_port" => {
                    port = value.parse().map_err(|_| invalid("invalid listen_port"))?
                }
                "fallback_channel" => {
                    fallback = if value == "auto" {
                        0
                    } else {
                        value
                            .parse::<u8>()
                            .ok()
                            .filter(|channel| (1..=30).contains(channel))
                            .ok_or_else(|| invalid("fallback_channel must be auto or 1–30"))?
                    }
                }
                "window" => window = value.parse().map_err(|_| invalid("invalid window"))?,
                _ => return Err(invalid("unknown configuration key")),
            }
        }
        if port < 1024 || fallback > 30 || !(1..=32).contains(&window) {
            return Err(invalid(
                "port must be >=1024, channel auto or 1–30, window 1–32",
            ));
        }
        Ok(Self {
            address: address.ok_or_else(|| invalid("device_address is required"))?,
            port,
            fallback,
            window,
        })
    }
}

fn cache_path(config: &Path) -> PathBuf {
    config.with_extension("channel")
}

fn cached_channel(config: &Path, address: &str) -> Option<u8> {
    let s = fs::read_to_string(cache_path(config)).ok()?;
    let (mac, channel) = s.trim().split_once(' ')?;
    let value: u8 = channel.parse().ok()?;
    (mac == address && (1..=30).contains(&value)).then_some(value)
}

fn valid_tspl(data: &[u8]) -> bool {
    let first = data
        .iter()
        .position(|b| !b.is_ascii_whitespace())
        .unwrap_or(data.len());
    let data = &data[first..];
    // Basic guard only. This is not a complete TSPL parser or security boundary.
    data.starts_with(b"SIZE ")
        && data.windows(5).any(|w| w == b"\nCLS\r" || w == b"\nCLS\n")
        && data.windows(7).any(|w| w == b"\nPRINT ")
}

fn read_job(reader: impl Read) -> io::Result<Vec<u8>> {
    let mut data = Vec::new();
    reader.take(MAX_JOB + 1).read_to_end(&mut data)?;
    if data.len() as u64 > MAX_JOB || !valid_tspl(&data) {
        return Err(invalid("oversized or unsupported TSPL job"));
    }
    Ok(data)
}

fn send(data: &[u8], cfg: &Config, path: &Path) -> io::Result<()> {
    let fallback = if cfg.fallback == 0 {
        cached_channel(path, &cfg.address).unwrap_or(0)
    } else {
        cfg.fallback
    };
    let mut child = Command::new(env::current_exe()?)
        .args([
            "--native-worker",
            &cfg.address,
            &fallback.to_string(),
            &cfg.window.to_string(),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()?;
    let result = child.stdin.take().expect("piped stdin").write_all(data);
    if let Err(e) = result {
        let _ = child.kill();
        let _ = child.wait();
        return Err(e);
    }
    let started = Instant::now();
    let timeout = Duration::from_secs(90 + data.len() as u64 / 2000);
    loop {
        if let Some(status) = child.try_wait()? {
            let output = child.wait_with_output()?;
            if !status.success() {
                return Err(io::Error::other(
                    "Bluetooth worker failed; inspect diagnostics",
                ));
            }
            if let Some(channel) = String::from_utf8_lossy(&output.stdout)
                .trim()
                .strip_prefix("CHANNEL ")
                .and_then(|s| s.parse::<u8>().ok())
                .filter(|v| (1..=30).contains(v))
            {
                // Cache only after a successful job, keyed to this printer.
                let cache = cache_path(path);
                let tmp = cache.with_extension("channel.tmp");
                if let Err(e) = fs::write(&tmp, format!("{} {}\n", cfg.address, channel))
                    .and_then(|_| fs::rename(&tmp, &cache))
                {
                    eprintln!("Could not save channel cache: {e}");
                }
            }
            println!("Bluetooth worker completed.");
            return Ok(());
        }
        if started.elapsed() > timeout {
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::Error::other("Bluetooth worker timed out"));
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn handle(stream: TcpStream, cfg: &Config, path: &Path) -> io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(30)))?;
    let data = read_job(&stream)?;
    println!("Received {} bytes.", data.len());
    send(&data, cfg, path)
}

const USAGE: &str = "Usage: mac-bt-label-bridge --list-paired | --probe ADDRESS | \
    --check-config PATH | --status PATH | --config PATH";

fn run() -> io::Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    match args.as_slice() {
        [flag] if flag == "--list-paired" => {
            unsafe { bridge_list_paired() };
            Ok(())
        }
        [flag] if flag == "--help" || flag == "-h" => {
            println!("{USAGE}");
            Ok(())
        }
        [flag] if flag == "--version" => {
            println!("mac-bt-label-bridge {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        [flag, address] if flag == "--probe" => {
            let address = CString::new(normalize_address(address)?)
                .map_err(|_| invalid("invalid address"))?;
            let channel = unsafe { bridge_probe_spp(address.as_ptr()) };
            if channel == 0 {
                return Err(io::Error::other("no SPP channel reported by SDP"));
            }
            println!("SPP channel {channel}");
            Ok(())
        }
        [flag, file] if flag == "--check-config" || flag == "--status" => {
            let cfg = Config::parse(&fs::read_to_string(file)?)?;
            let endpoint = (Ipv4Addr::LOCALHOST, cfg.port);
            if flag == "--check-config" {
                println!("{}", cfg.port);
            } else {
                // Binding tests whether the port is taken without queuing a print job.
                match TcpListener::bind(endpoint) {
                    Ok(_) => return Err(io::Error::other("configured loopback port is free")),
                    Err(e) if e.kind() == io::ErrorKind::AddrInUse => {
                        println!(
                            "Loopback port {} is in use. Confirm service identity with launchctl.",
                            cfg.port
                        );
                    }
                    Err(e) => return Err(e),
                }
            }
            Ok(())
        }
        [flag, address, fallback, window] if flag == "--native-worker" => {
            let addr = CString::new(normalize_address(address)?)
                .map_err(|_| invalid("invalid address"))?;
            let fallback: u8 = fallback.parse().map_err(|_| invalid("invalid channel"))?;
            let window: u8 = window.parse().map_err(|_| invalid("invalid window"))?;
            if fallback > 30 || !(1..=32).contains(&window) {
                return Err(invalid("bad worker options"));
            }
            let data = read_job(io::stdin().lock())?;
            let mut used = 0;
            let status = unsafe {
                bridge_native_send(
                    addr.as_ptr(),
                    fallback,
                    window,
                    data.as_ptr(),
                    data.len(),
                    &mut used,
                )
            };
            if status != 0 {
                return Err(io::Error::other(format!("native worker exit {status}")));
            }
            println!("CHANNEL {used}");
            Ok(())
        }
        [flag, file] if flag == "--config" => {
            let path = PathBuf::from(file);
            let cfg = Config::parse(&fs::read_to_string(&path)?)?;
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, cfg.port))?;
            println!("Listening on 127.0.0.1:{}", cfg.port);
            for incoming in listener.incoming() {
                match incoming {
                    Ok(stream) => {
                        if let Err(e) = handle(stream, &cfg, &path) {
                            eprintln!("Job failed: {e}. Check the printer before resending a job.");
                        }
                    }
                    Err(e) => eprintln!("Accept failed: {e}"),
                }
            }
            Ok(())
        }
        _ => Err(invalid(USAGE)),
    }
}

fn main() -> io::Result<()> {
    run()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn config_defaults() {
        let cfg = Config::parse("device_address=00:11:22:33:44:55").unwrap();
        assert_eq!(cfg.address, "00-11-22-33-44-55");
        assert_eq!((cfg.port, cfg.fallback, cfg.window), (19101, 0, 8));
    }
    #[test]
    fn rejects_bad_config() {
        for bad in [
            "device_address=invalid",
            "device_address=00-11-22-33-44-55\nwindow=0",
            "device_address=00-11-22-33-44-55\nfallback_channel=31",
            "device_address=00-11-22-33-44-55\nfallback_channel=0",
            "device_address=00-11-22-33-44-55\nlisten_port=80",
            "device_address=00-11-22-33-44-55\nwindow=8\nwindow=9",
        ] {
            assert!(Config::parse(bad).is_err());
        }
    }
    #[test]
    fn accepts_tspl_only() {
        assert!(valid_tspl(b"\nSIZE 100 mm,150 mm\r\nCLS\r\nPRINT 1,1\r\n"));
        assert!(!valid_tspl(b"%PDF-1.7"));
        assert!(!valid_tspl(b"SIZE 100 mm,150 mm\r\nPRINT 1,1\r\n"));
    }
}
