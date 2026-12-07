// Compile the C shim against the headers of apisix-runtime-dev.
//
// nginx-sys exports the include paths and defines it read from the -dev
// tree's objs/Makefile as DEP_NGINX_INCLUDE and DEP_NGINX_CFLAGS, so the shim
// sees exactly the headers the Rust bindings were generated from.
use std::env;

fn main() {
    println!("cargo:rerun-if-changed=src/shim.c");
    println!("cargo:rerun-if-env-changed=CONTRACT_BUILD_TAG");

    let includes = env::var_os("DEP_NGINX_INCLUDE").expect("DEP_NGINX_INCLUDE from nginx-sys");
    let mut build = cc::Build::new();
    for dir in env::split_paths(&includes) {
        build.include(dir);
    }
    if let Ok(cflags) = env::var("DEP_NGINX_CFLAGS") {
        for flag in cflags.split_whitespace() {
            if let Some(define) = flag.strip_prefix("-D") {
                match define.split_once('=') {
                    Some((name, value)) => build.define(name, value),
                    None => build.define(define, None),
                };
            }
        }
    }
    build.file("src/shim.c").compile("apisix_contract_shim");
}
