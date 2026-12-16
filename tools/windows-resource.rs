//! Build script of the crates that end up in the installer
//! (`ddskk-bridge-server.exe` and the TSF DLLs): embeds the product's icon
//! and its name.
//!
//! The TSF profile shows icon 0 of the DLL (`tip/register.rs`), so the
//! product's icon must stay the first one.

use std::path::PathBuf;

fn main() {
    let manifest_dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("set by cargo");
    let icon = PathBuf::from(manifest_dir).join("../../assets/icon.ico");
    println!("cargo:rerun-if-changed={}", icon.display());
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    winresource::WindowsResource::new()
        .set_icon(icon.to_str().expect("the path is UTF-8"))
        // Shown by the task manager and in the file's properties.
        .set("FileDescription", "DDSKK Bridge")
        .set("ProductName", "DDSKK Bridge")
        .compile()
        .expect("cannot embed the icon");
}
