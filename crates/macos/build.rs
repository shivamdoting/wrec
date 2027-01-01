use std::{
    env,
    path::PathBuf,
    process::{Command, Stdio},
};

fn main() {
    println!("cargo:rerun-if-changed=native/wrec_arm64.h");
    println!("cargo:rerun-if-changed=native/wrec_fmp4.h");
    println!("cargo:rerun-if-changed=native/wrec_fmp4.c");
    println!("cargo:rerun-if-changed=native/wrec_capture.h");
    println!("cargo:rerun-if-changed=native/wrec_capture.m");

    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }

    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let native_dir = manifest_dir.join("native");

    let target_arch = match env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("aarch64") => "arm64",
        Ok("x86_64") => "x86_64",
        _ => "arm64",
    };
    let is_release = env::var("PROFILE").as_deref() == Ok("release");
    let opt_flag = if is_release { "-O3" } else { "-O2" };

    let fmp4_obj = out_dir.join("wrec_fmp4.o");
    let capture_obj = out_dir.join("wrec_capture.o");
    let archive = out_dir.join("libwrec_capture.a");

    // Compile zero-allocation ARM64 NEON fragmented MP4/MOV muxer.
    compile_obj(
        &native_dir.join("wrec_fmp4.c"),
        &fmp4_obj,
        &[
            "-c",
            "-std=c11",
            opt_flag,
            "-Wall",
            "-Wextra",
            "-arch",
            target_arch,
            "-mmacosx-version-min=15.0",
            "-I",
            native_dir.to_str().unwrap(),
        ],
    );

    // Compile pure non-ARC Objective-C in-process SCStream + VideoToolbox engine.
    // Intentionally excludes AppKit and Swift runtime.
    compile_obj(
        &native_dir.join("wrec_capture.m"),
        &capture_obj,
        &[
            "-c",
            "-x",
            "objective-c",
            opt_flag,
            "-fno-objc-arc",
            "-Wall",
            "-Wextra",
            "-arch",
            target_arch,
            "-mmacosx-version-min=15.0",
            "-I",
            native_dir.to_str().unwrap(),
        ],
    );

    let ar = Command::new("ar")
        .args(["crs"])
        .arg(&archive)
        .arg(&fmp4_obj)
        .arg(&capture_obj)
        .stdin(Stdio::null())
        .output()
        .expect("failed to invoke ar");
    if !ar.status.success() {
        panic!(
            "failed to archive libwrec_capture.a:\n{}{}",
            String::from_utf8_lossy(&ar.stdout),
            String::from_utf8_lossy(&ar.stderr)
        );
    }

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=wrec_capture");

    // Minimal native frameworks — notably NO AppKit, NO Swift runtime, and NO
    // eager AVFoundation/AudioToolbox (those are dlopen'd lazily only when
    // system audio or microphone capture is actually enabled!).
    for fw in [
        "Foundation",
        "CoreFoundation",
        "CoreGraphics",
        "CoreMedia",
        "CoreVideo",
        "VideoToolbox",
        "ScreenCaptureKit",
    ] {
        println!("cargo:rustc-link-lib=framework={fw}");
    }
    println!("cargo:rustc-link-lib=objc");
}

fn compile_obj(src: &PathBuf, out: &PathBuf, flags: &[&str]) {
    let output = Command::new("xcrun")
        .arg("clang")
        .args(flags)
        .arg(src)
        .arg("-o")
        .arg(out)
        .env("MACOSX_DEPLOYMENT_TARGET", "15.0")
        .stdin(Stdio::null())
        .output()
        .expect("failed to invoke xcrun clang");

    if !output.status.success() {
        panic!(
            "failed to compile {}:\n{}{}",
            src.display(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }
}
