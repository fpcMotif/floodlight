use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo::rerun-if-changed=../core/src");
    println!("cargo::rerun-if-changed=../core/build.zig");
    println!("cargo::rerun-if-env-changed=NANOSPOT_ZIG");
    let out = PathBuf::from(std::env::var("OUT_DIR").expect("cargo sets OUT_DIR")).join("core");
    let pinned = std::path::absolute("../.tools/bin/zig").expect("the crate folder has a path");
    let zig = std::env::var("NANOSPOT_ZIG").map_or(pinned, PathBuf::from);
    let built = Command::new(&zig)
        .current_dir("../core")
        .args(["build", "--release", "--prefix"])
        .arg(&out)
        .arg("--cache-dir")
        .arg(out.join("cache"))
        .status();
    match built {
        Ok(status) if status.success() => {}
        Ok(status) => panic!("building nanospot-core failed: {status}"),
        Err(error) => panic!(
            "could not run {}: {error}. Run `make install-zig`, or set NANOSPOT_ZIG",
            zig.display()
        ),
    }
    println!(
        "cargo::rustc-link-search=native={}",
        out.join("lib").display()
    );
    println!("cargo::rustc-link-lib=static=nanospot_core");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        for lib in ["sqlite3", "objc", "System"] {
            println!("cargo::rustc-link-lib={lib}");
        }
        for framework in [
            "AppKit",
            "Foundation",
            "CoreGraphics",
            "CoreServices",
            "Carbon",
            "ApplicationServices",
            "Quartz",
            "ImageIO",
        ] {
            println!("cargo::rustc-link-lib=framework={framework}");
        }
    }
}
