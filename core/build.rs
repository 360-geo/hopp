use std::env;

/// Puts the binary at `target/<profile>/hopp_core` whatever the target, so
/// the Mac app's build finds it (apple/macOS/embed-core.sh).
fn main() {
    let output_dir = if env::var("PROFILE").unwrap() == "release" {
        "target/release"
    } else {
        "target/debug"
    };

    if env::var("TARGET").unwrap().contains("windows") {
        // Windows uses /OUT:filename.exe
        println!("cargo:rustc-link-arg-bin=hopp_core=/OUT:{output_dir}/hopp_core.exe");
    } else {
        // Unix systems use -o filename
        println!("cargo:rustc-link-arg-bin=hopp_core=-o");
        println!("cargo:rustc-link-arg-bin=hopp_core={output_dir}/hopp_core");
    }
}
