//! Bindings generator, run by Tools/build-core.sh. It lives in the crate so
//! that the generator and the library can never drift in version.
fn main() {
    uniffi::uniffi_bindgen_main()
}
