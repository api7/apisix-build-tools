#!/usr/bin/env bash
# Acceptance test of the apisix-runtime-dev contract.
#
# Run it on a machine where only apisix-runtime 2.x and apisix-runtime-dev are
# installed, without the runtime's build tree:
#
#   runtime-2/test/contract-test.sh [DEV_ROOT]
#
# DEV_ROOT defaults to $OR_PREFIX/dev. Requirements: cargo, a C compiler,
# libclang (for bindgen), curl, and nm/readelf from binutils.
#
# Checks:
#   1. a dynamic module builds from apisix-runtime-dev alone, with nginx-sys
#      bindings and a C shim (test/contract/);
#   2. it exports only its module symbols and apisix_rs_* functions, and does
#      not link OpenSSL;
#   3. nginx loads it; Lua reaches it through LuaJIT FFI and through a
#      package registered with lua-nginx-module's public API; struct fields
#      read in Rust match what nginx reports;
#   4. a Tokio runtime started in the worker makes an HTTPS request with
#      rustls and wakes the nginx event loop through an eventfd;
#   5. nginx -t, start, two reloads and a graceful quit leave no error in the
#      error log;
#   6. a module built against a -dev tree with another ABI fingerprint is
#      rejected at load time;
#   7. lua-nginx-module internals are not reachable from the -dev tree.
# It also reports, without failing, what a reload does after the module file
# is replaced in place.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OR_PREFIX=${OR_PREFIX:-/usr/local/openresty}
DEV_ROOT=$(cd "${1:-$OR_PREFIX/dev}" && pwd)
NGINX=$OR_PREFIX/nginx/sbin/nginx
OPENSSL=$OR_PREFIX/openssl3/bin/openssl
HTTP_PORT=${CONTRACT_HTTP_PORT:-18080}
TLS_PORT=${CONTRACT_TLS_PORT:-18443}

work=$(mktemp -d)
# nginx workers run as an unprivileged user when the master runs as root;
# they read the probe's CA certificate from here.
chmod 755 "$work"
prefix="$work/nginx"
failures=0

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
die() { echo "ERROR: $*" >&2; exit 2; }

for cmd in cargo cc curl nm readelf; do
    command -v "$cmd" >/dev/null || die "$cmd is required"
done
[ -x "$NGINX" ] || die "$NGINX not found"
[ -f "$DEV_ROOT/env.sh" ] || die "$DEV_ROOT is not an apisix-runtime-dev tree"
manifest_abi=$(sed -n 's/.*"abi_fingerprint": "\([0-9a-f]*\)".*/\1/p' "$DEV_ROOT/build-manifest.json")
[ -n "$manifest_abi" ] || die "no abi_fingerprint in $DEV_ROOT/build-manifest.json"

# build_module DEV_ROOT TAG: build the contract module against DEV_ROOT and
# print the path of a copy of the .so named after TAG. Builds share one
# target directory, so only the crates that depend on the change rebuild.
build_module() {
    (
        # shellcheck disable=SC1091
        . "$1/env.sh"
        CONTRACT_BUILD_TAG="$2" cargo build --release --locked \
            --manifest-path "$here/contract/Cargo.toml" --target-dir "$work/target" >&2
    )
    cp "$work/target/release/libapisix_runtime_contract.so" "$work/contract-$2.so"
    echo "$work/contract-$2.so"
}

http_get() {
    curl -sS --max-time 5 -o "$work/body" -w '%{http_code}' "http://127.0.0.1:$HTTP_PORT$1" || echo 000
}

worker_pids() {
    pgrep -P "$(cat "$prefix/logs/nginx.pid")" | sort | tr '\n' ' '
}

wait_new_workers() {
    local old="$1" i
    for i in $(seq 1 50); do
        if [ -n "$(worker_pids)" ] && [ "$(worker_pids)" != "$old" ]; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

# check_requests LABEL: the FFI, preload and Tokio probe checks.
check_requests() {
    local label="$1" code i
    code=$(http_get /ffi/contract)
    if [ "$code" == 200 ]; then pass "$label: Rust reads r->uri and r->method like nginx ($(cat "$work/body"))"
    else fail "$label: /ffi returned $code: $(cat "$work/body")"; fi

    code=$(curl -sS --max-time 5 -o "$work/body" -w '%{http_code}' -X POST \
        "http://127.0.0.1:$HTTP_PORT/ffi/$(printf 'x%.0s' $(seq 1 2000))" || echo 000)
    if [ "$code" == 200 ]; then pass "$label: the same holds for a POST with a 2005-byte URI ($(cat "$work/body"))"
    else fail "$label: POST /ffi/<long> returned $code: $(cat "$work/body")"; fi

    code=$(http_get /preload)
    if [ "$code" == 200 ] && grep -q "abi=$manifest_abi" "$work/body"; then
        pass "$label: T1 preload package and FFI agree on the ABI fingerprint"
    else
        fail "$label: /preload returned $code: $(cat "$work/body")"
    fi

    for i in $(seq 1 100); do
        code=$(http_get /probe-status)
        [ "$code" == 200 ] && [ "$(cat "$work/body")" == 200 ] && break
        sleep 0.2
    done
    if [ "$(cat "$work/body")" == 200 ]; then
        pass "$label: Tokio made an HTTPS request with rustls and woke the event loop"
    else
        fail "$label: probe status is $(cat "$work/body")"
    fi
}

echo "== apisix-runtime-dev: $DEV_ROOT (ABI $manifest_abi)"

# 1. Build from apisix-runtime-dev alone.
so=$(build_module "$DEV_ROOT" a)
[ -f "$so" ] || die "module build failed"
pass "the contract module builds from apisix-runtime-dev"

# 2. Exported and imported symbols.
exports=$(nm -D --defined-only "$so") || die "nm failed on $so"
unexpected=$(awk '{print $3}' <<< "$exports" \
    | grep -v -E '^(ngx_modules|ngx_module_names|ngx_module_order|ngx_http_apisix_contract_module|apisix_rs_[a-z0-9_]+)$' || true)
if [ -z "$unexpected" ]; then pass "the module exports only its module symbols and apisix_rs_* functions"
else fail "unexpected exported symbols: $(echo "$unexpected" | tr '\n' ' ')"; fi
dynamic=$(readelf -d "$so") || die "readelf failed on $so"
if grep NEEDED <<< "$dynamic" | grep -q -E 'libssl|libcrypto'; then
    fail "the module links OpenSSL: $(grep NEEDED <<< "$dynamic" | tr -s ' ')"
else
    pass "the module does not link OpenSSL"
fi

# 3-5. Load it into nginx.
mkdir -p "$prefix/conf" "$prefix/logs" "$work/modules"
cp "$so" "$work/modules/contract.so"

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=contract test CA" \
    -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
chmod 644 "$work/ca.crt"
"$OPENSSL" req -newkey rsa:2048 -nodes -subj "/CN=localhost" \
    -keyout "$prefix/conf/server.key" -out "$work/server.csr" 2>/dev/null
printf 'subjectAltName=DNS:localhost\n' > "$work/san.ext"
"$OPENSSL" x509 -req -in "$work/server.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" \
    -CAcreateserial -days 1 -extfile "$work/san.ext" -out "$prefix/conf/server.crt" 2>/dev/null

cat > "$prefix/conf/nginx.conf" <<EOF
load_module $work/modules/contract.so;

worker_processes 1;
error_log logs/error.log notice;
pid logs/nginx.pid;

env APISIX_CONTRACT_PROBE_ADDR=127.0.0.1:$TLS_PORT;
env APISIX_CONTRACT_PROBE_CA=$work/ca.crt;

events {}

http {
    access_log off;

    init_by_lua_block {
        local ffi = require("ffi")
        ffi.cdef[[
            long apisix_rs_contract_uri_len(const void *r);
            unsigned long apisix_rs_contract_method(const void *r);
            int apisix_rs_contract_probe_status(void);
            const char *apisix_rs_contract_abi(void);
            const char *apisix_rs_contract_build_tag(void);
        ]]
    }

    server {
        listen 127.0.0.1:$HTTP_PORT;

        location /ffi/ {
            content_by_lua_block {
                local ffi = require("ffi")
                local base = require("resty.core.base")
                local r = base.get_request()
                local uri_len = tonumber(ffi.C.apisix_rs_contract_uri_len(r))
                local method = tonumber(ffi.C.apisix_rs_contract_method(r))
                local ok = uri_len == #ngx.var.uri
                           and method == ngx["HTTP_" .. ngx.req.get_method()]
                ngx.status = ok and 200 or 500
                ngx.print("uri_len=", uri_len, " method=", method)
            }
        }

        location = /preload {
            content_by_lua_block {
                local ffi = require("ffi")
                local contract = require("apisix_contract")
                local so_abi = ffi.string(ffi.C.apisix_rs_contract_abi())
                ngx.status = contract.abi == so_abi and 200 or 500
                ngx.print("abi=", contract.abi, " so_abi=", so_abi,
                          " ngx_http_lua_version=", contract.ngx_http_lua_version)
            }
        }

        location = /probe-status {
            content_by_lua_block {
                ngx.print(require("ffi").C.apisix_rs_contract_probe_status())
            }
        }

        location = /tag {
            content_by_lua_block {
                local ffi = require("ffi")
                ngx.print(ffi.string(ffi.C.apisix_rs_contract_build_tag()))
            }
        }
    }

    server {
        listen 127.0.0.1:$TLS_PORT ssl;
        ssl_certificate server.crt;
        ssl_certificate_key server.key;

        location = /probe {
            return 200 "probe";
        }
    }
}
EOF

if "$NGINX" -p "$prefix" -c conf/nginx.conf -t 2> "$work/t.log"; then pass "nginx -t accepts the module"
else fail "nginx -t: $(cat "$work/t.log")"; fi

"$NGINX" -p "$prefix" -c conf/nginx.conf
for i in $(seq 1 50); do [ -n "$(worker_pids 2>/dev/null)" ] && break; sleep 0.2; done
check_requests "start"

for n in 1 2; do
    old=$(worker_pids)
    "$NGINX" -p "$prefix" -c conf/nginx.conf -s reload
    if wait_new_workers "$old"; then check_requests "reload $n"
    else fail "reload $n: no new worker"; fi
done

# Observation: replace the module file the way a package upgrade does (a new
# file renamed over the old one), then reload.
so_b=$(build_module "$DEV_ROOT" b)
cp "$so_b" "$work/modules/contract.so.new"
mv -f "$work/modules/contract.so.new" "$work/modules/contract.so"
old=$(worker_pids)
"$NGINX" -p "$prefix" -c conf/nginx.conf -s reload
if wait_new_workers "$old"; then
    code=$(http_get /tag)
    [ "$code" == 200 ] || echo "NOTE: /tag returned HTTP $code after replacing the module file"
    case "$(cat "$work/body")" in
        a) echo "NOTE: after replacing the module file, a reload kept running the old module; restart or upgrade the binary (USR2) to switch" ;;
        b) echo "NOTE: after replacing the module file, a reload loaded the new module" ;;
        *) echo "NOTE: after replacing the module file, /tag returned: $(cat "$work/body")" ;;
    esac
fi

"$NGINX" -p "$prefix" -c conf/nginx.conf -s quit
for i in $(seq 1 100); do [ -f "$prefix/logs/nginx.pid" ] || break; sleep 0.2; done
if [ -f "$prefix/logs/nginx.pid" ]; then fail "nginx did not quit gracefully"
else pass "nginx quit gracefully"; fi

if grep -E '\[(error|crit|alert|emerg)\]' "$prefix/logs/error.log"; then
    fail "the error log has errors (above)"
elif [ $? -eq 1 ]; then
    pass "no errors in the error log over start, reloads and quit"
else
    fail "cannot read $prefix/logs/error.log"
fi

# 6. A module built against another ABI fingerprint is rejected.
mkdir -p "$work/dev-other"
cp -a "$DEV_ROOT/." "$work/dev-other/"
sed -i -E 's/(#define NGX_APISIX_ABI +")[0-9a-f]+"/\1'"$(printf '0%.0s' $(seq 1 64))"'"/' \
    "$work/dev-other/nginx/objs/ngx_apisix_abi.h"
so_other=$(build_module "$work/dev-other" other)
cat > "$work/other.conf" <<EOF
load_module $so_other;
events {}
EOF
if "$NGINX" -p "$prefix" -c "$work/other.conf" -t 2> "$work/other.log"; then
    fail "nginx loaded a module built against another ABI fingerprint"
elif grep -q 'is not binary compatible' "$work/other.log"; then
    pass "a module built against another ABI fingerprint is rejected: $(grep -o 'module .*' "$work/other.log" | head -1)"
else
    fail "unexpected nginx -t failure: $(cat "$work/other.log")"
fi

# 7. lua-nginx-module internals are not part of the contract.
cc_flags=()
for inc in $(sed -n 's/^ALL_INCS = //p' "$DEV_ROOT/nginx/objs/Makefile" | tr ' ' '\n' | grep -v '^-I$'); do
    cc_flags+=("-I$DEV_ROOT/nginx/$inc")
done
for def in $(sed -n 's/^CFLAGS = //p' "$DEV_ROOT/nginx/objs/Makefile"); do
    cc_flags+=("$def")
done
printf '#include <ngx_config.h>\n#include <ngx_core.h>\n#include <ngx_http.h>\n#include <ngx_http_lua_api.h>\n' > "$work/t1.c"
if cc -fsyntax-only "${cc_flags[@]}" "$work/t1.c" 2> "$work/t1.log"; then
    pass "the public API (T1) compiles from apisix-runtime-dev"
else
    fail "T1 headers do not compile: $(head -5 "$work/t1.log")"
fi
for header in ngx_http_lua_common.h ndk.h ngx_http_apisix_module.h; do
    printf '#include <ngx_config.h>\n#include <ngx_core.h>\n#include <%s>\n' "$header" > "$work/t2.c"
    if cc -fsyntax-only "${cc_flags[@]}" "$work/t2.c" 2> "$work/t2.log"; then
        fail "internal header $header is reachable from apisix-runtime-dev"
    elif grep -q -E "$header: No such file|'$header' file not found" "$work/t2.log"; then
        pass "internal header $header is not reachable"
    else
        fail "including $header failed for another reason: $(head -3 "$work/t2.log")"
    fi
done

echo "== $failures failure(s)"
[ "$failures" -eq 0 ]
