fn main() {
    println!(
        "cargo:rustc-link-search=native={}/.build",
        env!("CARGO_MANIFEST_DIR")
    );
    println!("cargo:rustc-link-lib=dylib=LumaCore");
    println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../Frameworks");
    println!("cargo:rerun-if-changed=.build/libLumaCore.dylib");
}
