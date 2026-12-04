/// UniFFI's bindings generator, run through Cargo so its version always
/// matches the `uniffi` dependency: `cargo run --bin uniffi-bindgen generate ...`
fn main() {
    uniffi::uniffi_bindgen_main()
}
