//! Stops at once, with one clear message, anywhere but a Mac with Apple silicon.

#[allow(clippy::disallowed_methods, reason = "cargo tells build scripts the target only through the environment")]
fn main() {
    let target = |key| std::env::var(key).unwrap_or_default();
    if (target("CARGO_CFG_TARGET_OS").as_str(), target("CARGO_CFG_TARGET_ARCH").as_str()) != ("macos", "aarch64") {
        println!("cargo::error=computah drives macOS on Apple silicon only; build it for aarch64-apple-darwin");
    }
    println!("cargo::rerun-if-changed=build.rs");
}
