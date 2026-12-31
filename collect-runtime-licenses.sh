#!/usr/bin/env bash
# Collects the license and notice texts of everything that build-api7ee-runtime.sh
# links or bundles, from the source trees it has just built. Runs in its work
# directory and writes to ./licenses:
#
#   index.tsv                       group, name, version, and the SPDX expression
#                                   when the component declares one
#   <group>/<name>/<version>/...    the texts, at their path in the source tree
#
# The groups are "runtime", "wasmtime": the crates inside libwasmtime, and
# "etcdctl": the Go modules inside etcdctl.
# Fails when a component has no text.
set -euo pipefail

: "${OR_PREFIX:?}" "${OPENSSL_VERSION:?}" "${OPENRESTY_VERSION:?}" "${limit_ver:?}" "${ETCD_VERSION:?}"

PCRE_SHA256=${PCRE_SHA256:-"4e6ce03e0336e8b4a3d6c2b70b1c5e18590a5673a98186da90d4f33c23defc09"}
# the toolchain that etcdctl of ETCD_VERSION was built with
ETCD_GO_VERSION=${ETCD_GO_VERSION:-"1.16.15"}

workdir=$PWD
out=$workdir/licenses
openresty=$workdir/openresty-$OPENRESTY_VERSION
missing=()

# not built, or not part of what is built
prune=(-type d \( -name '.*' ! -name . -o -name t -o -name test -o -name tests -o -name testdata
    -o -name fuzz -o -name benches -o -name examples -o -name demos -o -name external \) -prune)

fetch() {
    curl -sSfL --retry 5 --retry-delay 5 -o "$2" "$1"
}

# The copyright section of a README, when it contains the license itself.
readme_section() {
    perl -0777 -ne '
        my @lines = split /\n/;
        my ($in, $text) = (0, "");
        for my $i (0 .. $#lines) {
            my $next = $lines[$i + 1] // "";
            if ($lines[$i] =~ /^#+\s/ || ($next =~ /^(=|-){3,}\s*$/ && $lines[$i] =~ /\S/)) {
                $in = $lines[$i] =~ /^#*\s*(copyright|licen[cs]e)/i;
            }
            $text .= "$lines[$i]\n" if $in && $lines[$i] !~ /^\[Back to TOC\]/;
        }
        print $text if $text =~ /copyright/i
            && $text =~ /Redistribution\s+and\s+use|Permission\s+is\s+hereby\s+granted/;
    ' "$1"
}

# Copyright statements in the comments of source files that the collected texts in
# <dir> do not have, with the license when the comment contains one.
source_notices() {
    local src=$1 dir=$2
    (cd "$src" && find . "${prune[@]}" -o -type f -regextype posix-extended \
        -iregex '.*\.(c|h|cc|cpp|hpp|lua)' -print0 | LC_ALL=C sort -z) \
        | (cd "$src" && SEEN=$dir xargs -0 perl -e '
            sub key { my $k = lc shift; $k =~ s/[^a-z]+/ /g; $k =~ s/^ | $//g; $k }
            my $seen = "";
            open(my $texts, "-|", "find", $ENV{SEEN}, qw(-type f -exec cat {} +)) or die;
            { local $/; $seen = key(<$texts> // "") }
            my $printed = "";
            for my $path (@ARGV) {
                open(my $in, "<", $path) or die "$path: $!";
                my $code = do { local $/; <$in> } // "";
                while ($code =~ m{(/\*.*?\*/|--\[(=*)\[.*?\]\2\]|(?:^[ \t]*//[^\n]*\n)+|(?:^[ \t]*--[^\n]*\n)+)}gsm) {
                    my @lines = map { s{^[ \t]*(?:/\*+|\*+/|\*|//+|--+(?:\[=*\[)?)?[ \t]?}{}r } split /\r?\n/, $1;
                    s{\s*(?:\*+/|\]=*\])?\s*$}{} for @lines;
                    my @new = grep { index("$seen $printed", key($_)) < 0 }
                              grep { /copyright(?:ed)?\s*(?:\(c\)|\xc2\xa9|\d{4}|by\b)|\(c\)\s*\d{4}/i } @lines;
                    next unless @new;
                    $printed .= " " . key($_) for @new;
                    my $grant = "@lines" =~ /redistribution and use|permission is hereby|permission to use|license to copy/i;
                    print "$path:\n\n", map({ "    $_\n" } $grant ? @lines : @new), "\n";
                }
            }')
}

# The comments of the Go sources that go-files.tsv lists for the module <name>
# which state a copyright or license that the collected texts in <dir> do not have.
# Code copied from other projects has its notice only there.
go_source_notices() {
    local name=$1 src=$2 dir=$3
    awk -F '\t' -v name="$name" -v prefix="$src/" \
        '$1 == name {print substr($4, length(prefix) + 1)}' "$workdir/go-files.tsv" \
        | LC_ALL=C sort | (cd "$src" && SEEN=$dir xargs -d '\n' perl -e '
            sub key { my $k = lc shift; $k =~ s/[^a-z]+/ /g; $k =~ s/^ | $//g; $k }
            open(my $texts, "-|", "find", $ENV{SEEN}, qw(-type f -exec cat {} +)) or die;
            my $seen = do { local $/; key(<$texts> // "") };
            for my $path (@ARGV) {
                open(my $in, "<", $path) or die "$path: $!";
                my $code = do { local $/; <$in> } // "";
                while ($code =~ m{(^[ \t]*/\*.*?\*/|(?:^[ \t]*//[^\n]*\n)+)}gsm) {
                    my $comment = $1;
                    next unless $comment =~ /copyright|\(c\)\s*\d{4}|licen[cs]ed under|public domain|redistribution and use|permission is hereby|permission to use/i;
                    my @lines = map { s{^[ \t]*(?:/\*+|\*+/|\*|//+)?[ \t]?}{}r } split /\r?\n/, $comment;
                    s{\s*(?:\*+/)?\s*$}{} for @lines;
                    my $key = key("@lines");
                    next if index(" $seen ", " $key ") >= 0;
                    $seen .= " $key";
                    print "$path:\n\n", map({ "    $_\n" } @lines), "\n";
                }
            }')
}

# collect <group> <name> <version> <source dir> [SPDX expression]
collect() {
    local group=$1 name=$2 version=$3 src=$4 spdx=${5:-} dir=$out/$1/$2/$3 file section
    mkdir -p "$dir"
    printf '%s\t%s\t%s\t%s\n' "$group" "$name" "$version" "$spdx" >> "$out/index.tsv"

    # Nested files belong to code that the component contains.
    while IFS= read -r file; do
        install -D -m 0644 "$src/$file" "$dir/$file"
    done < <(cd "$src" && find . "${prune[@]}" -o -type f -regextype posix-extended \
        -iregex '.*/((un)?licen[cs]e|copying|copyright|notice)([-._][^/]*)?' \
        ! -iregex '.*\.(c|h|rs|lua|go|py|pl|pm|ya?ml)' -print | LC_ALL=C sort)

    for file in "$src"/README*; do
        [ -f "$file" ] || continue
        section=$(readme_section "$file")
        [ -z "$section" ] || printf '%s\n' "$section" > "$dir/$(basename "$file")-license"
    done

    case $group in
    runtime) source_notices "$src" "$dir" ;;
    etcdctl) go_source_notices "$name" "$src" "$dir" ;;
    esac > "$workdir/source-notices"
    [ ! -s "$workdir/source-notices" ] || cp "$workdir/source-notices" "$dir/SOURCE-NOTICES"

    [ -n "$(find "$dir" -maxdepth 1 -type f -size +0 ! -name SOURCE-NOTICES)" ] || missing+=("$name $version")
}

# collect_dir <source dir>: name and version from <name>-<version>
collect_dir() {
    local base name version
    base=$(basename "$1")
    name=$(sed -E 's/-v?[0-9].*$//' <<< "$base")
    version=${base#"$name"-}
    version=${version#v}
    case $name in
    # the core can be patched to a later release than the directory name says
    nginx)
        version=$(sed -n 's/^#define NGINX_VERSION *"\(.*\)"/\1/p' "$1/src/core/nginx.h")
        # its place in the source repository; the release tarballs of nginx have it at the root
        [ -f "$1/LICENSE" ] || mv "$1/docs/text/LICENSE" "$1/LICENSE"
        ;;
    # replaced by a fork in the directory of the bundled version
    lua-resty-limit-traffic) version=$limit_ver ;;
    esac
    collect runtime "$name" "$version" "$1"
}

collect_openresty() {
    local dir
    collect runtime openresty "$OPENRESTY_VERSION" "$openresty-root"
    # what the generated Makefile builds or installs
    sed -n "s@^\tcd $openresty/build/\([^/ ]*\) .*@$openresty/build/\1@p" "$openresty/Makefile" \
        | LC_ALL=C sort -u > built-dirs
    # the modules linked into nginx; one of them can have several config files
    "$OR_PREFIX/nginx/sbin/nginx" -V 2>&1 | grep -oE -- '--add-module=[^ ]+' \
        | sed -E "s@^--add-module=@@; s@^\.\./@$openresty/build/@; s@^$openresty/\.\./([^/]+).*@$workdir/\1@" \
        | LC_ALL=C sort -u >> built-dirs
    while IFS= read -r dir; do
        collect_dir "$dir"
    done < built-dirs
}

# Installed from packages of openresty.org, which do not all have the texts.
collect_prebuilt() {
    local version include=$OR_PREFIX/zlib/include/zlib.h
    version=$(sed -n 's/^#define ZLIB_VERSION "\(.*\)"/\1/p' "$include")
    mkdir -p zlib-license
    # the notice at the start of zlib.h, which is also the license file of zlib
    sed -n '/Copyright (C)/,/madler@/p' "$include" > zlib-license/LICENSE
    collect runtime zlib "$version" zlib-license

    include=$OR_PREFIX/pcre/include/pcre.h
    version=$(awk '/^#define PCRE_MAJOR/ {major = $3} /^#define PCRE_MINOR/ {print major "." $3}' "$include")
    fetch "https://downloads.sourceforge.net/project/pcre/pcre/$version/pcre-$version.tar.gz" pcre.tar.gz
    echo "$PCRE_SHA256  pcre.tar.gz" | sha256sum -c -
    tar -xzf pcre.tar.gz
    collect runtime pcre "$version" "pcre-$version"
}

# <name> <version> <source dir> <SPDX expression> of the crates linked into the
# library of the package in the current directory. Proc macros and build
# dependencies are not linked.
linked_crates() {
    local manifests
    # where cargo has unpacked them: there can be a second registry cache
    manifests=$(cargo metadata "$@" --filter-platform "$rust_target" --format-version 1 \
        | grep -oE '"manifest_path":"[^"]+"' | cut -d '"' -f 4)
    cargo tree "$@" --target "$rust_target" -e normal,no-proc-macro --prefix none -f '{p}|{l}' > crates.txt
    sed 's/ (\*)$//' crates.txt | LC_ALL=C sort -u | while IFS='|' read -r package spdx; do
        read -r name version path <<< "$package"
        version=${version#v}
        path=${path#(}
        path=${path%)}
        [ -n "$path" ] || path=$(awk -v end="/$name-$version/Cargo.toml" \
            'substr($0, length($0) - length(end) + 1) == end {sub("/Cargo.toml$", ""); print}' <<< "$manifests")
        printf '%s\t%s\t%s\t%s\n' "$name" "$version" "$path" "${spdx//\// OR }"
    done
}

# libwasmtime is a release build of the wasmtime project, or built from the same
# tag by install-wasmtime.sh. Cargo.lock of the tag has the exact crates.
collect_wasmtime() {
    local wasm_dir lib tag src rust_version rust_src name version spdx dir commit unknown
    wasm_dir=$(echo "$workdir"/wasm-nginx-module-*)
    lib=$OR_PREFIX/wasmtime-c-api/lib/libwasmtime.so
    tag=$(sed -n 's/^VER=//p' "$wasm_dir/install-wasmtime.sh")
    src=$workdir/wasmtime-src
    if [ -d "$wasm_dir/wasmtime" ]; then
        # The library was built from this checkout. Most of it is not part of the
        # library, so it must not be collected with wasm-nginx-module.
        mv "$wasm_dir/wasmtime" "$src"
    else
        git -c advice.detachedHead=false clone -q --depth=1 -b "$tag" https://github.com/bytecodealliance/wasmtime "$src"
    fi
    # the manifests of the workspace refer to these; wasm-c-api has the license of wasm.h
    git -C "$src" submodule update -q --init --depth 1 \
        crates/wasi-common/WASI crates/wasi-crypto/spec crates/c-api/wasm-c-api

    # The library names the compiler, and so the standard library linked into it.
    rust_version=$(grep -aoE 'rustc version [0-9.]+' "$lib" | sort -u)
    rust_version=${rust_version#rustc version }
    if [[ ! "$rust_version" =~ ^[0-9.]+$ ]]; then
        echo "ERROR: no single rustc version in $lib: $rust_version" >&2
        exit 1
    fi
    fetch "https://static.rust-lang.org/dist/rust-src-$rust_version.tar.xz" rust-src.tar.xz
    tar -xJf rust-src.tar.xz
    rust_src=$workdir/rust-src-$rust_version

    (cd "$src/crates/c-api" && linked_crates --locked) > crates.tsv

    # rust-src has the lock file of the standard library, but not its workspace
    local std=$rust_src/rust-src/lib/rustlib/src/rust
    cat > "$std/Cargo.toml" <<EOF
[workspace]
members = ["library/std"]

[patch.crates-io]
rustc-std-workspace-core = { path = "library/rustc-std-workspace-core" }
rustc-std-workspace-alloc = { path = "library/rustc-std-workspace-alloc" }
rustc-std-workspace-std = { path = "library/rustc-std-workspace-std" }
EOF
    (cd "$std/library/std" && linked_crates --features backtrace,panic-unwind) \
        | awk -F '\t' -v std="$std/" 'index($3, std) != 1' >> crates.tsv
    LC_ALL=C sort -u -o crates.tsv crates.tsv

    mkdir -p rust-std/library
    cp "$rust_src"/{COPYRIGHT,LICENSE-APACHE,LICENSE-MIT} rust-std
    cp -R "$std"/library/{backtrace,portable-simd,stdarch} rust-std/library
    collect wasmtime rust-std "$rust_version" rust-std "MIT OR Apache-2.0"

    while IFS=$'\t' read -r name version dir spdx; do
        case $dir in
        "$src"/*)
            # one project with one license file at its root
            [ -f "$dir/LICENSE" ] || cp "$src/LICENSE" "$dir/LICENSE"
            ;;
        */fxhash-0.2.1)
            # The crate has no license file: the header of lib.rs refers to those
            # of the Rust project, which the code comes from.
            grep -q 'See the COPYRIGHT' "$dir/lib.rs"
            cp "$rust_src"/{COPYRIGHT,LICENSE-APACHE,LICENSE-MIT} "$dir"
            ;;
        */compiler_builtins-*)
            # Older crates do not have it: the README refers to the file in the repository.
            if ! compgen -G "$dir/LICENSE*" > /dev/null; then
                commit=$(sed -n 's/.*"sha1": "\([0-9a-f]*\)".*/\1/p' "$dir/.cargo_vcs_info.json")
                fetch "https://raw.githubusercontent.com/rust-lang/compiler-builtins/$commit/LICENSE.TXT" \
                    "$dir/LICENSE.TXT"
            fi
            ;;
        esac
        collect wasmtime "$name" "$version" "$dir" "$spdx"
    done < crates.tsv

    # The library has the source paths of many of its crates.
    unknown=$(comm -23 \
        <(grep -aoE 'registry/src/[^/]+/[A-Za-z0-9_.+-]+/' "$lib" | cut -d / -f 4 | LC_ALL=C sort -u) \
        <(awk -F '\t' '{print $1 "-" $2}' crates.tsv | LC_ALL=C sort -u))
    if [ -n "$unknown" ]; then
        printf 'ERROR: crates in %s that are not in its list of crates:\n%s\n' "$lib" "$unknown" >&2
        exit 1
    fi
}

# etcdctl is a release build of etcd. The packages and files that are linked for
# this architecture come from the sources of the tag.
collect_etcdctl() {
    local binary=$OR_PREFIX/bin/etcdctl go=$workdir/go/bin/go src=$workdir/etcd arch=amd64 name version dir
    [ "$(uname -m)" != aarch64 ] || arch=arm64
    fetch "https://go.dev/dl/go$ETCD_GO_VERSION.linux-$arch.tar.gz" go.tar.gz
    tar -xzf go.tar.gz
    if [ "$("$go" version "$binary")" != "$binary: go$ETCD_GO_VERSION" ]; then
        echo "ERROR: ETCD_GO_VERSION is $ETCD_GO_VERSION, but $("$go" version "$binary")" >&2
        exit 1
    fi
    git -c advice.detachedHead=false clone -q --depth=1 -b "v$ETCD_VERSION" https://github.com/etcd-io/etcd "$src"

    # <module> <version> <module dir> <file>; the main module has no version
    (cd "$src/etcdctl" && GOPATH=$workdir/gopath CGO_ENABLED=0 "$go" list -deps -f '
        {{- $module := "go-std\t'"$ETCD_GO_VERSION\t$workdir/go"'" }}
        {{- with .Module }}{{ $module = printf "%s\t%s\t%s" .Path (or .Version "v'"$ETCD_VERSION"'") .Dir }}{{ end }}
        {{- $dir := .Dir }}
        {{- range .GoFiles }}{{ printf "%s\t%s/%s\n" $module $dir . }}{{ end }}
        {{- range .SFiles }}{{ printf "%s\t%s/%s\n" $module $dir . }}{{ end }}
        {{- range .HFiles }}{{ printf "%s\t%s/%s\n" $module $dir . }}{{ end }}' .) \
        | sed '/^$/d' > go-files.tsv
    cut -f 1-3 go-files.tsv | LC_ALL=C sort -u > modules.tsv

    if ! diff <(awk -F '\t' '$1 != "go-std" {print $1 "\t" $2}' modules.tsv) \
        <("$go" version -m "$binary" | awk -F '\t' -v main="v$ETCD_VERSION" '
            $2 == "mod" {print $3 "\t" main}
            $2 == "dep" {print $3 "\t" $4}' | LC_ALL=C sort); then
        echo "ERROR: $binary has other modules than the sources of etcd $ETCD_VERSION" >&2
        exit 1
    fi

    # not part of the library, but with license files
    rm -rf go/src/cmd go/misc
    while IFS=$'\t' read -r name version dir; do
        collect etcdctl "$name" "$version" "$dir"
    done < modules.tsv
}

if ! command -v cargo > /dev/null; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --default-toolchain 1.69
    # shellcheck source=/dev/null
    source "$HOME/.cargo/env"
fi
export CARGO_REGISTRIES_CRATES_IO_PROTOCOL=sparse
rust_target=$(rustc -vV | sed -n 's/^host: //p')

mkdir "$out"
mkdir "$openresty-root"
cp "$openresty/COPYRIGHT" "$openresty-root"

collect runtime openssl "$OPENSSL_VERSION" "openssl-$OPENSSL_VERSION"
collect_prebuilt
# before collect_openresty: takes the checkout of Wasmtime out of wasm-nginx-module
collect_wasmtime
collect_openresty
collect_etcdctl
LC_ALL=C sort -u -o "$out/index.tsv" "$out/index.tsv"

if [ ${#missing[@]} -gt 0 ]; then
    printf 'ERROR: no license text found for: %s\n' "${missing[@]}" >&2
    exit 1
fi
echo "collected the license texts of $(wc -l < "$out/index.tsv") components"
