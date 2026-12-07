#!/usr/bin/env bash
# Build apisix-runtime 2.x, the runtime of Apache APISIX v4.
#
# Compared with build-apisix-runtime.sh, which builds the 1.x line used by
# APISIX 3.x:
#   - every source is pinned in runtime-2/sources.lock and verified by
#     SHA-256 or commit SHA, and downloads verify TLS certificates;
#   - wasm-nginx-module is not built;
#   - after configure, an ABI fingerprint of the patched and configured
#     headers is written to objs/ngx_apisix_abi.h; apisix-nginx-module's
#     nginx-module_signature_abi.patch appends it to NGX_MODULE_SIGNATURE,
#     so nginx rejects dynamic modules built against other headers;
#   - apisix-runtime-dev, the contract for building dynamic modules such as
#     APISIX v4's ngx_http_apisix_rs_module.so, is installed to $OR_PREFIX/dev
#     (see runtime-2/dev.sh).
#
# To build a source from a local checkout, set <NAME>_SRC (see
# runtime-2/sources.lock), e.g.
#   APISIX_NGINX_MODULE_SRC=$HOME/apisix-nginx-module ./build-apisix-runtime-2.sh
# Running the script from inside a checkout whose directory is named after a
# source has the same effect, which the module repositories' CI relies on.
set -euo pipefail
set -x

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/runtime-2/lib.sh"
lockfile="$script_dir/runtime-2/sources.lock"

runtime_version=${runtime_version:-0.0.0}
case "$runtime_version" in
    0.0.0|2.*) ;;
    *) rt2_die "build-apisix-runtime-2.sh builds runtime 2.x, got runtime_version=$runtime_version" ;;
esac

debug_args=${debug_args:-}
ENABLE_FIPS=${ENABLE_FIPS:-"false"}
OPENSSL_CONF_PATH=${OPENSSL_CONF_PATH:-$script_dir/conf/openssl3/openssl.cnf}

OR_PREFIX=${OR_PREFIX:="/usr/local/openresty"}
OPENSSL_PREFIX=${OPENSSL_PREFIX:=$OR_PREFIX/openssl3}
zlib_prefix=${zlib_prefix:-${OR_PREFIX}/zlib}
pcre_prefix=${pcre_prefix:-${OR_PREFIX}/pcre}
export OR_PREFIX OPENSSL_PREFIX zlib_prefix pcre_prefix runtime_version

cc_opt=${cc_opt:-"-DNGX_LUA_ABORT_AT_PANIC -I$zlib_prefix/include -I$pcre_prefix/include -I$OPENSSL_PREFIX/include"}
ld_opt=${ld_opt:-"-L$zlib_prefix/lib -L$pcre_prefix/lib -L$OPENSSL_PREFIX/lib -Wl,-rpath,$zlib_prefix/lib:$pcre_prefix/lib:$OPENSSL_PREFIX/lib"}

# Versions come from the lock file only, so that what is built is what was
# verified.
OPENSSL_VERSION_PINNED=$(rt2_lock_field "$lockfile" openssl 3)
OPENRESTY_VERSION_PINNED=$(rt2_lock_field "$lockfile" openresty 3)
for v in OPENSSL_VERSION OPENRESTY_VERSION; do
    pinned_var="${v}_PINNED"
    if [ -n "${!v:-}" ] && [ "${!v}" != "${!pinned_var}" ]; then
        rt2_die "$v=${!v} differs from runtime-2/sources.lock (${!pinned_var}); update the lock file instead"
    fi
done
OPENSSL_VERSION=$OPENSSL_VERSION_PINNED
OPENRESTY_VERSION=$OPENRESTY_VERSION_PINNED
src_dir() {
    echo "$1-$(rt2_lock_field "$lockfile" "$1" 3)"
}

install_openssl_3() {
    local fips=""
    if [ "$ENABLE_FIPS" == "true" ]; then
        fips="enable-fips"
    fi
    # required for openssl 3.x config
    cpanm IPC/Cmd.pm
    cd "openssl-${OPENSSL_VERSION}/"
    export LDFLAGS="-Wl,-rpath,$zlib_prefix/lib:$OPENSSL_PREFIX/lib"
    ./config $fips \
      shared \
      zlib \
      enable-camellia enable-seed enable-rfc3779 \
      enable-cms enable-md2 enable-rc5 \
      enable-weak-ssl-ciphers \
      --prefix=$OPENSSL_PREFIX \
      --libdir=lib               \
      --with-zlib-lib=$zlib_prefix/lib \
      --with-zlib-include=$zlib_prefix/include
    make -j $(nproc) LD_LIBRARY_PATH= CC="gcc"
    sudo make install_sw install_ssldirs
    if [ -f "$OPENSSL_CONF_PATH" ]; then
        sudo cp "$OPENSSL_CONF_PATH" "$OPENSSL_PREFIX"/ssl/openssl.cnf
    fi
    if [ "$ENABLE_FIPS" == "true" ]; then
        $OPENSSL_PREFIX/bin/openssl fipsinstall -out $OPENSSL_PREFIX/ssl/fipsmodule.cnf -module $OPENSSL_PREFIX/lib/ossl-modules/fips.so
        sudo sed -i 's@# .include fipsmodule.cnf@.include '"$OPENSSL_PREFIX"'/ssl/fipsmodule.cnf@g; s/# \(fips = fips_sect\)/\1\nbase = base_sect\n\n[base_sect]\nactivate=1\n/g' $OPENSSL_PREFIX/ssl/openssl.cnf
    fi
    unset LDFLAGS
    cd ..
}

if ([ $# -gt 0 ] && [ "$1" == "latest" ]) || [ "$runtime_version" == "0.0.0" ]; then
    debug_args="--with-debug"
fi

prev_workdir="$PWD"
workdir=$(mktemp -d)
cd "$workdir" || exit 1

rt2_fetch_sources "$lockfile" "$prev_workdir" "$workdir/sources.resolved"
cat "$workdir/sources.resolved"

install_openssl_3

openresty_dir="$workdir/openresty-${OPENRESTY_VERSION}"
multi_upstream_dir=$(src_dir ngx_multi_upstream_module)
apisix_nginx_module_dir=$(src_dir apisix-nginx-module)
mod_dubbo_dir=$(src_dir mod_dubbo)
lua_var_nginx_module_dir=$(src_dir lua-var-nginx-module)
lua_resty_events_dir=$(src_dir lua-resty-events)
ngx_http_ffi_client_dir=$(src_dir ngx_http_ffi_client)
limit_traffic_dir=$(src_dir lua-resty-limit-traffic)

cd "$multi_upstream_dir" || exit 1
./patch.sh "$openresty_dir"
cd ..

cd "$apisix_nginx_module_dir/patch" || exit 1
./patch.sh "$openresty_dir"
cd ../..

luajit_xcflags=${luajit_xcflags:="-DLUAJIT_NUMMODE=2 -DLUAJIT_ENABLE_LUA52COMPAT"}
no_pool_patch=${no_pool_patch:-}

cd "$openresty_dir" || exit 1

# Replace the bundled lua-resty-limit-traffic with API7's fork.
or_limit_ver=0.09
if [ ! -d "bundle/lua-resty-limit-traffic-$or_limit_ver" ]; then
    rt2_die "the official repository of lua-resty-limit-traffic has been updated, please sync to API7's repository."
fi
rm -rf "bundle/lua-resty-limit-traffic-$or_limit_ver"
cp -r "../$limit_traffic_dir" "bundle/lua-resty-limit-traffic-$or_limit_ver"
rm -rf "bundle/lua-resty-limit-traffic-$or_limit_ver/.git"

# ngx_http_ffi_client compiles against lua-nginx-module's public API, which it
# reaches through the bundled copy rather than a separate checkout.
ngx_lua_bundle_dir=$(find bundle -maxdepth 1 -type d -name 'ngx_lua-*' | head -n 1)
export NGX_HTTP_LUA_MODULE_DIR="$PWD/$ngx_lua_bundle_dir"

# Modules that APISIX v4 does not use. Compared with the 1.x recipe, the
# optional addition, auth_request, secure_link, random_index, gzip_static,
# sub, dav, flv, mp4 and gunzip modules are not enabled either.
#   - OpenResty modules: echo and headers-more stay, because the APISIX
#     test suite uses echo and nginx.conf uses more_set_input_headers.
#     ngx_devel_kit goes with the modules that need it (set-misc,
#     form-input, encrypted-session, array-var); APISIX does not use
#     ndk.set_var.
#   - nginx modules for serving files or other upstream protocols.
# Do not add --without-http-cache or --without-pcre: both change the module
# signature, and proxy-cache needs the HTTP cache.
without_unused="
    --without-http_xss_module
    --without-http_coolkit_module
    --without-http_set_misc_module
    --without-http_form_input_module
    --without-http_encrypted_session_module
    --without-http_srcache_module
    --without-http_lua_upstream_module
    --without-http_array_var_module
    --without-http_memc_module
    --without-http_redis2_module
    --without-http_redis_module
    --without-ngx_devel_kit_module
    --without-http_ssi_module
    --without-http_userid_module
    --without-http_autoindex_module
    --without-http_empty_gif_module
    --without-http_browser_module
    --without-http_memcached_module
    --without-http_scgi_module
    --without-http_uwsgi_module
    --without-http_fastcgi_module
"

./configure --prefix="$OR_PREFIX" \
    --with-cc-opt="-DAPISIX_RUNTIME_VER=$runtime_version $cc_opt" \
    --with-ld-opt="$ld_opt" \
    $debug_args \
    --add-module="../$mod_dubbo_dir" \
    --add-module="../$multi_upstream_dir" \
    --add-module="../$apisix_nginx_module_dir" \
    --add-module="../$apisix_nginx_module_dir/src/stream" \
    --add-module="../$apisix_nginx_module_dir/src/meta" \
    --add-module="../$lua_var_nginx_module_dir" \
    --add-module="../$lua_resty_events_dir" \
    --add-module="../$ngx_http_ffi_client_dir" \
    --with-poll_module \
    --with-pcre-jit \
    --without-http_rds_json_module \
    --without-http_rds_csv_module \
    --without-lua_rds_parser \
    --with-stream \
    --with-stream_ssl_module \
    --with-stream_ssl_preread_module \
    --with-stream_realip_module \
    --with-http_v2_module \
    --with-http_v3_module \
    --without-mail_pop3_module \
    --without-mail_imap_module \
    --without-mail_smtp_module \
    --with-http_stub_status_module \
    --with-http_realip_module \
    $without_unused \
    --with-threads \
    --with-compat \
    --with-luajit-xcflags="$luajit_xcflags" \
    $no_pool_patch \
    -j`nproc`

# Stage apisix-runtime-dev and generate the ABI fingerprint before make, so
# the runtime is compiled with the fingerprint in its module signature.
"$script_dir/runtime-2/dev.sh" stage "$workdir" "$openresty_dir"

make -j`nproc`
sudo make install
cd ..

cd "$lua_resty_events_dir" || exit 1
sudo install -d "$OR_PREFIX"/lualib/resty/events/
sudo install -m 664 lualib/resty/events/*.lua "$OR_PREFIX"/lualib/resty/events/
sudo install -d "$OR_PREFIX"/lualib/resty/events/compat/
sudo install -m 644 lualib/resty/events/compat/*.lua "$OR_PREFIX"/lualib/resty/events/compat/
cd ..

# the C module needs its FFI bindings on the runtime's lua_package_path
sudo install -d "$OR_PREFIX"/lualib/resty/
sudo install -m 644 "$ngx_http_ffi_client_dir"/lib/resty/ngx_http_ffi_client.lua \
    "$OR_PREFIX"/lualib/resty/

cd "$apisix_nginx_module_dir" || exit 1
sudo OPENRESTY_PREFIX="$OR_PREFIX" make install
cd ..

"$script_dir/runtime-2/dev.sh" install "$workdir" "$openresty_dir"
