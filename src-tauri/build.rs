use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    #[cfg(target_os = "macos")]
    compile_swift_screen_recorder();

    tauri_build::build();
}

#[cfg(target_os = "macos")]
fn compile_swift_screen_recorder() {
    let swift_src = PathBuf::from("native/screen_recorder.swift");
    println!("cargo:rerun-if-changed={}", swift_src.display());

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR not set"));
    let lib_path = out_dir.join("libvoiceover_screen_recorder.a");

    let arch = match env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("x86_64") => "x86_64",
        _ => "arm64",
    };
    let deployment_target = env::var("MACOSX_DEPLOYMENT_TARGET")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "11.0".to_string());
    let target = format!("{arch}-apple-macosx{deployment_target}");

    let status = Command::new("swiftc")
        .args([
            "-O",
            "-parse-as-library",
            "-emit-library",
            "-static",
            "-target",
            &target,
            "-module-name",
            "VoiceOverScreenRecorder",
            "-o",
        ])
        .arg(&lib_path)
        .arg(&swift_src)
        .status()
        .expect("Failed to invoke swiftc — ensure Xcode Command Line Tools are installed");

    assert!(
        status.success(),
        "swiftc failed to compile {}",
        swift_src.display()
    );

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=voiceover_screen_recorder");

    // Query Swift's runtime library search paths (toolchain compat libs + /usr/lib/swift)
    let mut added_usr_lib_swift = false;
    if let Ok(info_out) = Command::new("swiftc")
        .args(["-target", &target, "-print-target-info"])
        .output()
    {
        if info_out.status.success() {
            let stdout = String::from_utf8_lossy(&info_out.stdout);
            for path in extract_runtime_library_paths(&stdout) {
                if path == "/usr/lib/swift" {
                    added_usr_lib_swift = true;
                }
                println!("cargo:rustc-link-search=native={path}");
            }
        }
    }
    if !added_usr_lib_swift {
        println!("cargo:rustc-link-search=native=/usr/lib/swift");
    }
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
    // Weak-link ScreenCaptureKit so deployment target 11.0 launches cleanly even on pre-12.3 macOS
    println!("cargo:rustc-link-arg=-Wl,-weak_framework,ScreenCaptureKit");
    for framework in [
        "AVFoundation",
        "CoreMedia",
        "CoreVideo",
        "CoreImage",
        "CoreGraphics",
        "Metal",
        "AppKit",
        "Foundation",
    ] {
        println!("cargo:rustc-link-lib=framework={framework}");
    }
}

/// Extract string entries from `"runtimeLibraryPaths": [ ... ]` in `swiftc -print-target-info` JSON
/// without needing a build-dependency on `serde_json`.
#[cfg(target_os = "macos")]
fn extract_runtime_library_paths(json: &str) -> Vec<String> {
    let Some(start_key) = json.find("\"runtimeLibraryPaths\"") else {
        return Vec::new();
    };
    let rest = &json[start_key..];
    let Some(open) = rest.find('[') else {
        return Vec::new();
    };
    let after_open = &rest[open + 1..];
    let Some(close) = after_open.find(']') else {
        return Vec::new();
    };
    after_open[..close]
        .split(',')
        .filter_map(|item| {
            let trimmed = item.trim();
            trimmed
                .strip_prefix('"')
                .and_then(|s| s.strip_suffix('"'))
                .map(|s| s.to_string())
        })
        .collect()
}
