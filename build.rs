use std::{env, path::PathBuf, process::Command};

fn main() {
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let arch = match env::var("CARGO_CFG_TARGET_ARCH").unwrap().as_str() {
        "aarch64" => "arm64",
        "x86_64" => "x86_64",
        _ => panic!("RelayTab requires a Mac"),
    };
    println!("cargo:rerun-if-changed=native");
    println!("cargo:rerun-if-changed=vendor");
    for entry in std::fs::read_dir("native").unwrap() {
        let source = entry.unwrap().path();
        if !source.extension().is_some_and(|e| e == "m") {
            continue;
        }
        let file = source.file_stem().unwrap().to_str().unwrap();
        let object = out.join(format!("{file}.o"));
        let status = Command::new("xcrun")
            .args([
                "clang",
                "-arch",
                arch,
                "-mmacosx-version-min=13.0",
                "-fobjc-arc",
                "-Os",
                "-Wall",
                "-c",
            ])
            .arg(&source)
            .arg("-o")
            .arg(&object)
            .status()
            .unwrap();
        assert!(status.success(), "compiling {file}.m");
        println!("cargo:rustc-link-arg={}", object.display());
    }
    // Rust links with -nodefaultlibs. Clang's @available checks need its
    // target runtime, which the C driver would normally add automatically.
    let runtime = Command::new("xcrun")
        .args(["clang", "-print-file-name=libclang_rt.osx.a"])
        .output()
        .unwrap();
    assert!(runtime.status.success());
    println!(
        "cargo:rustc-link-arg={}",
        String::from_utf8(runtime.stdout).unwrap().trim()
    );
    let search = out.join("Search.o");
    let status = Command::new("xcrun")
        .args([
            "swiftc",
            "-target",
            &format!("{arch}-apple-macosx13.0"),
            "-parse-as-library",
            "-whole-module-optimization",
            "-Osize",
            "-emit-object",
            "vendor/SearchTestable.swift",
            "native/Search.swift",
            "-o",
        ])
        .arg(&search)
        .status()
        .unwrap();
    assert!(status.success(), "compiling window search");
    println!("cargo:rustc-link-arg={}", search.display());
    let sdk = Command::new("xcrun")
        .arg("--show-sdk-path")
        .output()
        .unwrap();
    assert!(sdk.status.success());
    println!(
        "cargo:rustc-link-search=native={}/usr/lib/swift",
        String::from_utf8(sdk.stdout).unwrap().trim()
    );
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
    for framework in [
        "AppKit",
        "ApplicationServices",
        "ServiceManagement",
        "QuartzCore",
        "Carbon",
        "UniformTypeIdentifiers",
        "ScreenCaptureKit",
        "Security",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
    println!("cargo:rustc-link-lib=objc");
}
