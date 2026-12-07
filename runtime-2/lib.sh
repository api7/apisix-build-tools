#!/usr/bin/env bash
# Helpers shared by build-apisix-runtime-2.sh and runtime-2/dev.sh.
# This file is sourced, not executed.

rt2_die() {
    echo "ERROR: $*" >&2
    exit 1
}

# rt2_lock_entries LOCKFILE: print the non-comment lines of a sources.lock.
rt2_lock_entries() {
    grep -v -E '^[[:space:]]*(#|$)' "$1"
}

# rt2_lock_field LOCKFILE NAME FIELD: print one field (1-based) of a source.
rt2_lock_field() {
    local value
    value=$(rt2_lock_entries "$1" | awk -F'|' -v n="$2" -v f="$3" '$1 == n { print $f }')
    [ -n "$value" ] || rt2_die "source $2 is not in $1"
    echo "$value"
}

# rt2_src_var NAME: the override variable for a source, e.g.
# apisix-nginx-module -> APISIX_NGINX_MODULE_SRC.
rt2_src_var() {
    echo "$1" | tr '[:lower:]-' '[:upper:]_' | sed 's/$/_SRC/'
}

rt2_download() {
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --retry-delay 2 -o "$out" "$url"
    else
        wget -q --tries=3 -O "$out" "$url"
    fi
}

rt2_fetch_tarball() {
    local name="$1" version="$2" url="$3" sha256="$4"
    local file="${url##*/}"
    rt2_download "$url" "$file"
    echo "$sha256  $file" | sha256sum -c - || rt2_die "checksum mismatch for $file"
    mkdir "$name-$version"
    tar -xzf "$file" -C "$name-$version" --strip-components=1
}

rt2_fetch_git() {
    local name="$1" version="$2" url="$3" commit="$4"
    local dir="$name-$version"
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || rt2_die "pin of $name is not a full commit SHA: $commit"
    mkdir "$dir"
    git -C "$dir" init -q
    git -C "$dir" fetch -q --depth 1 "$url" "$commit"
    git -C "$dir" checkout -q FETCH_HEAD
    [ "$(git -C "$dir" rev-parse HEAD)" == "$commit" ] \
        || rt2_die "$name checked out $(git -C "$dir" rev-parse HEAD), expected $commit"
}

# rt2_fetch_sources LOCKFILE CALLER_DIR RESOLVED_FILE
#
# Unpack every source of LOCKFILE into <name>-<version> under the current
# directory. A source is taken from a local directory instead when
#   - <NAME>_SRC is set, or
#   - CALLER_DIR is a checkout named after the source (the module
#     repositories' CI runs the build from inside their own checkout).
# Each source's origin is appended to RESOLVED_FILE as
# name|kind|version|url|pin|origin.
rt2_fetch_sources() {
    local lockfile="$1" caller_dir="$2" resolved="$3"
    local name kind version url pin var override origin
    : > "$resolved"
    while IFS='|' read -r name kind version url pin; do
        var=$(rt2_src_var "$name")
        override="${!var:-}"
        if [ -z "$override" ] && [ "$(basename "$caller_dir")" == "$name" ]; then
            override="$caller_dir"
        fi

        if [ -n "$override" ]; then
            [ -d "$override" ] || rt2_die "$var=$override is not a directory"
            cp -r "$override" "$name-$version"
            origin="local:$override"
            if git -C "$override" rev-parse HEAD >/dev/null 2>&1; then
                origin="$origin@$(git -C "$override" rev-parse HEAD)"
            fi
        else
            case "$kind" in
                tarball) rt2_fetch_tarball "$name" "$version" "$url" "$pin" ;;
                git)     rt2_fetch_git "$name" "$version" "$url" "$pin" ;;
                *)       rt2_die "unknown kind $kind of $name" ;;
            esac
            origin="pinned"
        fi
        echo "$name|$kind|$version|$url|$pin|$origin" >> "$resolved"
    done < <(rt2_lock_entries "$lockfile")
}

# rt2_json_string VALUE: VALUE as a JSON string literal.
rt2_json_string() {
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\t'/\\t}
    s=${s//$'\n'/\\n}
    printf '"%s"' "$s"
}
