#!/usr/bin/env bash
# Export apisix-runtime-dev: the headers and build metadata needed to build
# nginx dynamic modules, in particular Apache APISIX v4's
# ngx_http_apisix_rs_module.so, against an apisix-runtime 2.x build.
#
#   dev.sh stage WORKDIR OPENRESTY_DIR
#       Run after configure, before make. Copies the contract headers into
#       WORKDIR/dev-stage, writes a relocatable objs/Makefile, computes the
#       ABI fingerprint and writes objs/ngx_apisix_abi.h into the nginx build
#       directory, so that the runtime itself is compiled with it.
#
#   dev.sh install WORKDIR OPENRESTY_DIR
#       Run after make install. Adds the dependency headers, licenses,
#       build-manifest.json and env.sh, then installs the tree to $OR_PREFIX/dev.
#
# Layers of the contract:
#   T0  patched and configured nginx headers, generated objs headers, and the
#       OpenSSL, PCRE, zlib and LuaJIT headers they need. A change alters the
#       ABI fingerprint and requires rebuilding the module, not changing it.
#   T1  versioned public APIs of other modules: ngx_http_lua_api.h.
#   T2  everything else (ngx_lua internals, ngx_devel_kit,
#       apisix-nginx-module and ngx_http_ffi_client internals). Not exported.
#
# Environment: OR_PREFIX, OPENSSL_PREFIX, zlib_prefix, pcre_prefix,
# runtime_version.
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$script_dir/lib.sh"

: "${OR_PREFIX:?}" "${OPENSSL_PREFIX:?}" "${zlib_prefix:?}" "${pcre_prefix:?}"
runtime_version=${runtime_version:-0.0.0}

# Headers that must never be exported (T2). Checked after staging.
t2_headers="ngx_http_lua_common.h ngx_http_lua_util.h ngx_http_lua_shdict.h
ngx_meta_lua_api.h ndk.h ngx_http_apisix_module.h ngx_stream_lua_request.h"

# only_dir GLOB...: the single directory matched by a glob ending in "/".
only_dir() {
    [ "$#" -eq 1 ] && [ -d "$1" ] || rt2_die "expected exactly one directory, got: $*"
    echo "${1%/}"
}

nginx_build_dir() {
    local dir
    dir=$(only_dir "$1"/build/nginx-*/)
    [ -d "$dir/objs" ] || rt2_die "nginx under $1/build is not configured"
    echo "$dir"
}

# make_var MAKEFILE NAME: the value of NAME, with continuation lines joined.
make_var() {
    awk -v name="$2" '
        { line = line $0 }
        line ~ /\\$/ { sub(/\\$/, " ", line); next }
        line ~ "^" name "[ \t]*=" {
            sub("^" name "[ \t]*=[ \t]*", "", line)
            print line
            exit
        }
        { line = "" }
    ' "$1"
}

# flag_values FLAG WORDS...: the arguments of every -I or -D in WORDS,
# accepting both "-Ifoo" and "-I foo".
flag_values() {
    local flag="$1" expect=0 word
    shift
    for word in "$@"; do
        if [ "$expect" -eq 1 ]; then
            echo "$word"
            expect=0
        elif [ "$word" == "$flag" ]; then
            expect=1
        elif [[ "$word" == "$flag"* ]]; then
            echo "${word#"$flag"}"
        fi
    done
}

# dep_include PATH: where a dependency include directory lives in the tree,
# relative to dev/nginx, or nothing if PATH is not a known dependency.
dep_include() {
    case "$1" in
        "$OPENSSL_PREFIX/include"|"$zlib_prefix/include"|"$pcre_prefix/include")
            echo "../deps/include" ;;
        */luajit/include/luajit-*)
            echo "../deps/include/$(basename "$1")" ;;
    esac
}

# configure_args NGINX_DIR WORKDIR: the configure arguments, with the
# temporary build directory (OpenResty makes add-on paths absolute) replaced
# by a placeholder so that the value does not depend on where it was built.
configure_args() {
    sed -n 's/^#define NGX_CONFIGURE "\(.*\)"$/\1/p' "$1/objs/ngx_auto_config.h" \
        | sed "s#$2#<build>#g"
}

# The runtime version is passed to the compiler as -DAPISIX_RUNTIME_VER, so
# it shows up in the configure arguments and CFLAGS. It is not part of the
# ABI: drop it from the fingerprint inputs.
strip_runtime_version() {
    sed -E 's/-DAPISIX_RUNTIME_VER=[^ '"'"'"]*//g; s/  +/ /g'
}

# find_header PREFIX NAME: path of header NAME, looked up first in PREFIX/include
# and then where the compiler finds system headers. A native build without
# the openresty-pcre and openresty-zlib packages uses the system libraries.
find_header() {
    local d
    for d in "$1/include" /usr/local/include "/usr/include/$(gcc -dumpmachine 2>/dev/null)" /usr/include; do
        if [ -f "$d/$2" ]; then
            echo "$d/$2"
            return
        fi
    done
    rt2_die "cannot find $2"
}

pcre_header() {
    find_header "$pcre_prefix" "$1"
}

uses_pcre2() {
    grep -q '^#define NGX_PCRE2 ' "$1/objs/ngx_auto_config.h"
}

abi_majors() {
    local nginx_dir="$1" openresty_dir="$2"
    local ssl luajit pcre
    ssl=$(readelf -d "$OPENSSL_PREFIX/lib/libssl.so" | sed -n 's/.*Library soname: \[\(.*\)\].*/\1/p')
    [ -n "$ssl" ] || rt2_die "cannot read the soname of $OPENSSL_PREFIX/lib/libssl.so"
    luajit=$(basename "$(only_dir "$openresty_dir"/bundle/LuaJIT-*/)" | sed -E 's/^LuaJIT-([0-9]+\.[0-9]+).*/\1/')
    if uses_pcre2 "$nginx_dir"; then
        pcre="pcre2-$(sed -n 's/^#define PCRE2_MAJOR *\([0-9]*\).*/\1/p' "$(pcre_header pcre2.h)")"
    else
        pcre="pcre-$(sed -n 's/^#define PCRE_MAJOR *\([0-9]*\).*/\1/p' "$(pcre_header pcre.h)")"
    fi
    echo "openssl=$ssl luajit=$luajit pcre=$pcre"
}

# fingerprint_inputs WORKDIR NGINX_DIR OPENRESTY_DIR DEFINES
fingerprint_inputs() {
    local workdir="$1" nginx_dir="$2" openresty_dir="$3" defines="$4" f
    local stage="$workdir/dev-stage"
    (cd "$stage" && find nginx modules -type f -name '*.h' ! -name ngx_apisix_abi.h | LC_ALL=C sort) \
    | while read -r f; do
        if [ "$f" == nginx/objs/ngx_auto_config.h ]; then
            # NGX_CONFIGURE carries the runtime version and NGX_COMPILER the
            # compiler version; neither changes the ABI.
            printf 'header %s %s\n' "$f" \
                "$(grep -v -E '^#define NGX_(CONFIGURE|COMPILER) ' "$stage/$f" | sha256sum | cut -d' ' -f1)"
        else
            printf 'header %s %s\n' "$f" "$(sha256sum < "$stage/$f" | cut -d' ' -f1)"
        fi
    done
    printf 'defines %s\n' "$(echo "$defines" | tr ' ' '\n' | grep -v '^APISIX_RUNTIME_VER=' | LC_ALL=C sort | tr '\n' ' ')"
    printf 'configure %s\n' "$(configure_args "$nginx_dir" "$workdir" | strip_runtime_version)"
    printf 'target %s %s\n' "$(uname -m)" "$(getconf GNU_LIBC_VERSION | tr ' ' '-')"
    printf 'abi %s\n' "$(abi_majors "$nginx_dir" "$openresty_dir")"
}

stage() {
    local workdir="$1" openresty_dir="$2"
    local nginx_dir stage all_incs cflags path src_path inc
    local -a words incs defines
    nginx_dir=$(nginx_build_dir "$openresty_dir")
    stage="$workdir/dev-stage"
    rm -rf "$stage"
    mkdir -p "$stage/nginx/objs" "$stage/modules"

    # Include paths of the build, mapped into the tree.
    all_incs=$(make_var "$nginx_dir/objs/Makefile" ALL_INCS)
    read -r -a words <<< "$all_incs"
    while read -r path; do
        # OpenResty passes most add-on directories as absolute paths.
        if [[ "$path" == /* ]]; then src_path="$path"; else src_path="$nginx_dir/$path"; fi
        case "$path" in
            objs)
                inc="objs" ;;
            src/*)
                mkdir -p "$stage/nginx/$path"
                find "$nginx_dir/$path" -maxdepth 1 -name '*.h' -exec cp {} "$stage/nginx/$path/" \;
                inc="$path" ;;
            */ngx_lua-*/src/api)
                mkdir -p "$stage/modules/ngx_lua/api"
                cp "$src_path/ngx_http_lua_api.h" "$stage/modules/ngx_lua/api/"
                inc="../modules/ngx_lua/api" ;;
            *)
                inc=$(dep_include "$path")
                if [ -z "$inc" ]; then
                    echo "apisix-runtime-dev: not exporting include path $path (internal)"
                    continue
                fi ;;
        esac
        incs+=("$inc")
    done < <(flag_values -I "${words[@]}")
    cp "$nginx_dir/objs/ngx_auto_config.h" "$nginx_dir/objs/ngx_auto_headers.h" "$stage/nginx/objs/"

    # Defines and dependency include paths from CFLAGS; the other compiler
    # flags are not part of the contract.
    cflags=$(make_var "$nginx_dir/objs/Makefile" CFLAGS)
    read -r -a words <<< "$cflags"
    mapfile -t defines < <(flag_values -D "${words[@]}" | awk '!seen[$0]++')
    while read -r path; do
        inc=$(dep_include "$path")
        if [ -n "$inc" ]; then
            incs+=("$inc")
        fi
    done < <(flag_values -I "${words[@]}")
    mapfile -t incs < <(printf '%s\n' "${incs[@]}" | awk '!seen[$0]++')

    {
        echo "# Generated by apisix-build-tools (runtime-2/dev.sh) for apisix-runtime-dev."
        echo "# Only the variables read by nginx-sys (ngx-rust) are kept. Include paths"
        echo "# are relative to the nginx directory of this tree, so the tree can move."
        echo
        printf 'CFLAGS ='
        printf ' -D%s' "${defines[@]}"
        echo
        echo
        printf 'ALL_INCS ='
        printf ' -I %s' "${incs[@]}"
        echo
    } > "$stage/nginx/objs/Makefile"

    for f in $t2_headers; do
        if [ -n "$(find "$stage" -name "$f" -print -quit)" ]; then
            rt2_die "internal header $f must not be exported"
        fi
    done

    fingerprint_inputs "$workdir" "$nginx_dir" "$openresty_dir" "${defines[*]}" > "$stage/abi-inputs.txt"
    local abi
    abi=$(sha256sum < "$stage/abi-inputs.txt" | cut -d' ' -f1)
    cat > "$stage/nginx/objs/ngx_apisix_abi.h" <<EOF
/* Generated by apisix-build-tools (runtime-2/dev.sh). Do not edit. */

#ifndef _NGX_APISIX_ABI_H_INCLUDED_
#define _NGX_APISIX_ABI_H_INCLUDED_

#define NGX_APISIX_ABI  "$abi"

#endif /* _NGX_APISIX_ABI_H_INCLUDED_ */
EOF
    cp "$stage/nginx/objs/ngx_apisix_abi.h" "$nginx_dir/objs/"
    echo "$abi" > "$workdir/abi-fingerprint"
    echo "apisix-runtime ABI fingerprint: $abi"
}

write_manifest() {
    local workdir="$1" openresty_dir="$2" stage="$3"
    local nginx_dir abi nginx_version version_string signature first=1
    local name kind version url pin origin
    nginx_dir=$(nginx_build_dir "$openresty_dir")
    abi=$(cat "$workdir/abi-fingerprint")
    nginx_version=$(sed -n 's/^#define nginx_version *\([0-9]*\).*/\1/p' "$nginx_dir/src/core/nginx.h")
    version_string=$("$OR_PREFIX/nginx/sbin/nginx" -V 2>&1 | head -1 | sed 's/^nginx version: //')
    # Every module of the binary embeds NGX_MODULE_SIGNATURE; read it back
    # to record exactly what a dynamic module must match.
    signature=$(grep -a -o -m1 -E '[0-9]+,[0-9]+,[0-9]+,[01]{30,}(,apisix-abi:[0-9a-f]{64})?' \
        "$OR_PREFIX/nginx/sbin/nginx" | head -n 1)
    case "$signature" in
        *",apisix-abi:$abi") ;;
        *) rt2_die "the nginx binary does not carry the ABI fingerprint (signature: $signature)" ;;
    esac

    {
        echo "{"
        echo "  \"schema\": 1,"
        echo "  \"runtime_version\": $(rt2_json_string "$runtime_version"),"
        echo "  \"abi_fingerprint\": $(rt2_json_string "$abi"),"
        echo "  \"target\": {"
        echo "    \"arch\": $(rt2_json_string "$(uname -m)"),"
        echo "    \"libc\": $(rt2_json_string "$(getconf GNU_LIBC_VERSION)"),"
        echo "    \"os\": $(rt2_json_string "$(. /etc/os-release && echo "$ID $VERSION_ID")")"
        echo "  },"
        echo "  \"nginx\": {"
        echo "    \"version_string\": $(rt2_json_string "$version_string"),"
        echo "    \"nginx_version\": $nginx_version,"
        echo "    \"module_signature\": $(rt2_json_string "$signature"),"
        echo "    \"configure_args\": $(rt2_json_string "$(configure_args "$nginx_dir" "$workdir")")"
        echo "  },"
        echo "  \"abi_majors\": $(rt2_json_string "$(abi_majors "$nginx_dir" "$openresty_dir")"),"
        echo "  \"public_api\": {"
        echo "    \"ngx_http_lua_version\": $(sed -n 's/^#define ngx_http_lua_version *\([0-9]*\).*/\1/p' "$stage/modules/ngx_lua/api/ngx_http_lua_api.h")"
        echo "  },"
        echo "  \"compiler\": $(rt2_json_string "$(sed -n 's/^#define NGX_COMPILER *"\(.*\)"$/\1/p' "$nginx_dir/objs/ngx_auto_config.h")"),"
        echo "  \"sources\": ["
        while IFS='|' read -r name kind version url pin origin; do
            [ "$first" -eq 1 ] || echo ","
            first=0
            printf '    {"name": %s, "kind": %s, "version": %s, "url": %s, "pin": %s, "origin": %s}' \
                "$(rt2_json_string "$name")" "$(rt2_json_string "$kind")" \
                "$(rt2_json_string "$version")" "$(rt2_json_string "$url")" \
                "$(rt2_json_string "$pin")" "$(rt2_json_string "$origin")"
        done < "$workdir/sources.resolved"
        echo
        echo "  ]"
        echo "}"
    } > "$stage/build-manifest.json"
}

write_env() {
    local stage="$1" abi="$2"
    cat > "$stage/env.sh" <<EOF
# Source this file from bash to build nginx dynamic modules against this
# apisix-runtime-dev tree, for example with ngx-rust (nginx-sys).
APISIX_RUNTIME_DEV_ROOT=\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)
export APISIX_RUNTIME_DEV_ROOT
export APISIX_RUNTIME_VERSION="$runtime_version"
export APISIX_RUNTIME_ABI="$abi"
export NGINX_BUILD_DIR="\$APISIX_RUNTIME_DEV_ROOT/nginx/objs"
EOF
}

write_licenses() {
    local workdir="$1" openresty_dir="$2" stage="$3"
    local nginx_dir lic="$stage/LICENSES"
    nginx_dir=$(nginx_build_dir "$openresty_dir")
    mkdir -p "$lic"
    cp "$nginx_dir/LICENSE" "$lic/nginx.LICENSE"
    cp "$openresty_dir/COPYRIGHT" "$lic/openresty.COPYRIGHT"
    cp "$(only_dir "$openresty_dir"/bundle/LuaJIT-*/)/COPYRIGHT" "$lic/luajit.COPYRIGHT"
    cp "$(only_dir "$workdir"/openssl-*/)/LICENSE.txt" "$lic/openssl.LICENSE.txt"
    cp "$(only_dir "$workdir"/apisix-nginx-module-*/)/LICENSE" "$lic/apisix-nginx-module.LICENSE"
    cat > "$lic/NOTICE" <<'EOF'
apisix-runtime-dev bundles header files from the following projects, each
under its own license:

  nginx (patched by OpenResty and apisix-nginx-module)  2-clause BSD    nginx.LICENSE
  OpenResty, including lua-nginx-module                  2-clause BSD    openresty.COPYRIGHT
  apisix-nginx-module patches                            Apache-2.0      apisix-nginx-module.LICENSE
  LuaJIT                                                 MIT             luajit.COPYRIGHT
  OpenSSL                                                Apache-2.0      openssl.LICENSE.txt
  PCRE                                                   BSD             see the header files
  zlib                                                   zlib License    see zlib.h
EOF
}

install_tree() {
    local workdir="$1" openresty_dir="$2"
    local stage="$workdir/dev-stage" abi luajit_inc
    [ -f "$workdir/abi-fingerprint" ] || rt2_die "run 'dev.sh stage' before 'dev.sh install'"
    abi=$(cat "$workdir/abi-fingerprint")

    mkdir -p "$stage/deps/include"
    cp -r "$OPENSSL_PREFIX/include/openssl" "$stage/deps/include/"
    cp "$(find_header "$zlib_prefix" zlib.h)" "$(find_header "$zlib_prefix" zconf.h)" "$stage/deps/include/"
    if uses_pcre2 "$(nginx_build_dir "$openresty_dir")"; then
        cp "$(pcre_header pcre2.h)" "$stage/deps/include/"
    else
        cp "$(pcre_header pcre.h)" "$stage/deps/include/"
    fi
    luajit_inc=$(only_dir "$OR_PREFIX"/luajit/include/luajit-*/)
    mkdir -p "$stage/deps/include/$(basename "$luajit_inc")"
    cp "$luajit_inc"/*.h "$stage/deps/include/$(basename "$luajit_inc")/"

    write_licenses "$workdir" "$openresty_dir" "$stage"
    write_manifest "$workdir" "$openresty_dir" "$stage"
    write_env "$stage" "$abi"

    sudo rm -rf "$OR_PREFIX/dev"
    sudo mkdir -p "$OR_PREFIX/dev"
    sudo cp -a "$stage/." "$OR_PREFIX/dev/"
    echo "apisix-runtime-dev installed to $OR_PREFIX/dev"
}

case "${1:-}" in
    stage)   stage "$2" "$3" ;;
    install) install_tree "$2" "$3" ;;
    *)       rt2_die "usage: $0 stage|install WORKDIR OPENRESTY_DIR" ;;
esac
