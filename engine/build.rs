fn main() {
    // libwebrtc's Objective-C code relies on categories (NSString+StdString
    // and others), which a static library only brings along with -ObjC.
    // Without it, its static initializers throw at launch. This covers what
    // Cargo links itself (tests, the cdylib); the iOS app sets the same flag
    // in its Xcode project, since Xcode links the staticlib there.
    if std::env::var("CARGO_CFG_TARGET_VENDOR").as_deref() == Ok("apple") {
        println!("cargo:rustc-link-arg=-ObjC");
    }
}
