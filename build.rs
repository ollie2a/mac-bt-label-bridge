use std::{env, path::PathBuf, process::Command};

fn main() {
    assert_eq!(
        env::var("CARGO_CFG_TARGET_OS").unwrap(),
        "macos",
        "macOS is required"
    );
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let object = out.join("rfcomm.o");
    let status = Command::new("xcrun")
        .args(["clang", "-c", "-O2", "-arch"])
        .arg(match env::var("CARGO_CFG_TARGET_ARCH").unwrap().as_str() {
            "aarch64" => "arm64",
            "x86_64" => "x86_64",
            arch => panic!("unsupported architecture: {arch}"),
        })
        .arg("src/rfcomm.m")
        .arg("-o")
        .arg(&object)
        .status()
        .expect("Xcode Command Line Tools required");
    assert!(status.success(), "Objective-C compilation failed");
    println!("cargo:rustc-link-arg={}", object.display());
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=IOBluetooth");
    println!("cargo:rustc-link-lib=objc");
    println!("cargo:rerun-if-changed=src/rfcomm.m");
}
