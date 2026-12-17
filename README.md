# mac-bt-label-bridge

A local macOS bridge for thermal label printers that accept TSPL over Bluetooth Classic SPP. A CUPS queue renders a print job through your printer’s driver and sends the resulting TSPL over loopback. The bridge forwards it using Apple’s native RFCOMM API with a bounded window of asynchronous writes.

**Development preview.** A device-specific prototype transferred a 124,412-byte job in 8.4 seconds to a Vretti 4B-2054K-compatible printer on Apple Silicon. The generalized version still needs physical validation. Use a separate queue and port and keep your working installation available.

## Build and select a printer

Requires macOS, Xcode Command Line Tools, and a stable Rust toolchain. CI builds preview archives for Apple Silicon and Intel. For a CI download, use the artifact matching `uname -m` and run `shasum -a 256 -c *.sha256` before extracting the archive. The archives are unsigned development builds.

```sh
cargo test --locked
cargo build --release --locked
bridge=./target/release/mac-bt-label-bridge
"$bridge" --list-paired
```

Pair and power on the printer in macOS Bluetooth settings before listing devices. `--list-paired` shows addresses and names for paired devices. To check whether a candidate advertises the standard SPP service, run `"$bridge" --probe ADDRESS` with its listed address. The probe queries SDP and sends zero print bytes. A probe can fail while the device is asleep, out of range or omits its SPP record. Keep device addresses private.

Copy `config.example.conf` to `config.local.conf`, set `device_address`, and choose a `listen_port` unused by your current setup. Leave `fallback_channel=auto` unless you have independently verified the printer’s channel. The bridge caches channels only after completed transfers and keys the cache to the configured device. An explicit fallback takes precedence over the saved fallback, while SPP records still take precedence on the initial open. The default write window is eight packets.

```sh
"$bridge" --check-config config.local.conf
"$bridge" --config config.local.conf
```

The first command validates the file and prints its port. Run the bridge in Terminal for the first test so you can see connection errors and respond to a macOS Bluetooth permission prompt. `--status config.local.conf` reports port occupancy without submitting bytes. Check the process or LaunchAgent separately to confirm service identity.

## Create a separate CUPS queue

The vendor PPD and any matching filters must already be installed on your Mac. The bridge expects a job beginning with `SIZE` and containing `CLS` and `PRINT` lines. PDF, IPP, AirPrint and BLE-only printers are outside its transport support. The project ships no vendor driver.

With your test port and the path to your locally installed, compatible PPD, run the following. Pick an unused queue name and keep your current default printer.

```sh
lpstat -p
sudo lpadmin -p BTLabelBridgeTest -E \
  -v socket://127.0.0.1:19101 \
  -P /path/to/compatible-vendor.ppd
```

Alternatively, create a separate queue with the same AppSocket URI and driver through the CUPS administration UI if available. Select the test queue explicitly when printing. Test with a non-sensitive label. For a cropped shipping PDF, select the proper media size, often 4 × 6 inches, and try Scale to Fit if the label is blank.

## Install as a login service

After the foreground test, stop that bridge with Control-C. From the source root, run the following as your logged-in user. For a CI archive, set `bridge=./mac-bt-label-bridge` from the extracted directory.

```sh
bash install.sh "$bridge" config.local.conf
launchctl print "gui/$(id -u)/io.github.ollie2a.mac-bt-label-bridge"
```

The installer validates the configuration, rejects an occupied port and refuses to overwrite an existing installation. It copies the binary and config to `~/Library/Application Support/io.github.ollie2a.mac-bt-label-bridge/` and starts a per-user LaunchAgent. Logs `stdout.log` and `stderr.log` live in the same directory. The installed config is a separate copy. After editing it, restart the agent with `launchctl kickstart -k "gui/$(id -u)/io.github.ollie2a.mac-bt-label-bridge"`. Wait for idle before restarting or uninstalling.

```sh
bash uninstall.sh
sudo lpadmin -x BTLabelBridgeTest  # Only if this is your test queue.
```

Uninstall removes the managed agent, its copied configuration, logs and channel cache. Save anything you need from that directory first. Queue setup and removal are separate steps.

## Troubleshooting and limits

- **No SPP channel or open failure.** Confirm Bluetooth permission, pairing, power and range. A printer may accept only one connection at a time. Ensure other jobs have finished before testing. The worker rediscovers after a failed open and opens a fresh connection for each subsequent job.
- **CUPS shows completed, but no label came out.** Check the bridge’s diagnostics and the printer. AppSocket can report delivery to the bridge without a Bluetooth or physical-print acknowledgement. The bridge never replays an interrupted transfer. Check for a partially printed label before resubmitting.
- **Unsupported job.** Use the TSPL-generating vendor filter, correct paper size and a separate test queue. The content check is a basic guard and jobs are capped at 64 MiB.
- **Local access.** Jobs are accepted on unauthenticated IPv4 loopback. Any local process can submit a job. Keep the port local and the configuration, cache and logs private.

See [development and validation](DEVELOPMENT.md) for the hardware test checklist. [MIT License](LICENSE).
