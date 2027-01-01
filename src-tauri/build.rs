fn main() {
    // Nothing this script does belongs in a metadata collection; see
    // `cargo_is_collecting_metadata` for why skipping it is load-bearing.
    if !cargo_is_collecting_metadata() {
        build_macos_codesign();
        #[cfg(feature = "macos-mach-lab")]
        build_macos_mach_lab();
    }
}

fn build_macos_codesign() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let source = "src/daemon_identity/macos_codesign.c";
    cc::Build::new()
        .file(source)
        .file("src/daemon_identity/macos_exit_observer.c")
        .file("src/daemon_identity/macos_mach_control.c")
        .file("src/daemon_identity/macos_mach_notify.c")
        .define("_DARWIN_C_SOURCE", None)
        .flag("-Wno-deprecated-declarations")
        .std("c11")
        .warnings(true)
        .compile("a2s_macos_codesign");
    println!("cargo:rerun-if-changed={source}");
    println!("cargo:rerun-if-changed=src/daemon_identity/macos_codesign.h");
    println!("cargo:rerun-if-changed=src/daemon_identity/macos_exit_observer.c");
    println!("cargo:rerun-if-changed=src/daemon_identity/macos_exit_observer.h");
    println!("cargo:rerun-if-changed=src/daemon_identity/macos_mach_control.c");
    println!("cargo:rerun-if-changed=src/daemon_identity/macos_mach_control.h");
    println!("cargo:rerun-if-changed=src/daemon_identity/macos_mach_notify.c");
    println!("cargo:rustc-link-lib=framework=Security");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
    println!("cargo:rustc-link-lib=bsm");
}

/// A native, explicitly enabled local experiment. It is not part of default
/// binaries or release packaging and deliberately supports native macOS only.
#[cfg(feature = "macos-mach-lab")]
fn build_macos_mach_lab() {
    use std::{path::PathBuf, process::Command};
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    assert_eq!(
        std::env::var("HOST").ok(),
        std::env::var("TARGET").ok(),
        "Mach lab only supports native builds"
    );
    let out = PathBuf::from(std::env::var_os("OUT_DIR").expect("OUT_DIR"));
    let source = "src/bin/agent2ssh_daemon/mach_lab/server.c";
    let object = out.join("a2s_mach_lab.o");
    let library = out.join("liba2s_mach_lab.a");
    let status = Command::new("clang")
        .args([
            "-std=c11",
            "-D_DARWIN_C_SOURCE",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wno-deprecated-declarations",
            "-O1",
            "-c",
            source,
            "-o",
        ])
        .arg(&object)
        .status()
        .expect("run clang for Mach lab");
    assert!(status.success(), "Mach lab C compilation failed");
    let status = Command::new("ar")
        .arg("crs")
        .arg(&library)
        .arg(&object)
        .status()
        .expect("run ar for Mach lab");
    assert!(status.success(), "Mach lab archive failed");
    println!("cargo:rerun-if-changed={source}");
    println!("cargo:rerun-if-changed=src/bin/agent2ssh_daemon/mach_lab/protocol.h");
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=a2s_mach_lab");
    println!("cargo:rustc-link-lib=bsm");
}

/// Leave `main` alone when cargo is only describing the package.
///
/// `cargo metadata --filter-platform <other platform>` runs build scripts for
/// *the host*, so without this guard the C glue above would be compiled for a
/// platform whose build was only being described, not built. While collecting,
/// cargo prefixes `RUSTFLAGS` with a unit separator (`\u{1f}`) when it hands
/// them to a build script; a real build never has an empty first flag.
fn cargo_is_collecting_metadata() -> bool {
    std::env::var("CARGO_ENCODED_RUSTFLAGS").is_ok_and(|flags| flags.starts_with('\u{1f}'))
}
