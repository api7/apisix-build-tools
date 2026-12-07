#!/usr/bin/env bash
set -euo pipefail
set -x
mkdir /output
dist=$(cat /tmp/dist)
codename=$(cat /tmp/codename)

# Determine the name of artifact
# The defaut is apisix-runtime
artifact="apisix-runtime"
if [ "$ARTIFACT" != "0" ]; then
    artifact=${ARTIFACT}
fi

ARCH=${ARCH:-`(uname -m | tr '[:upper:]' '[:lower:]')`}

pkg_version="$RUNTIME_VERSION"
dev_dir=""
case "$RUNTIME_VERSION" in
    2.*)
        # A pre-release version such as 2.0.0-alpha.1 is packaged as
        # 2.0.0~alpha.1, which deb and rpm order before 2.0.0.
        pkg_version=$(echo "$RUNTIME_VERSION" | sed 's/-/~/')
        # runtime 2.x ships apisix-runtime-dev as its own package.
        if [ -d /tmp/build/output/openresty/dev ]; then
            dev_dir=/tmp/build/dev-output
            mkdir -p "$dev_dir/openresty"
            mv /tmp/build/output/openresty/dev "$dev_dir/openresty/"
        fi
        ;;
esac

fpm -f -s dir -t "$PACKAGE_TYPE" \
    --"$PACKAGE_TYPE"-dist "$dist" \
    -n "$artifact" \
    -a "$(uname -i)" \
    -v "$pkg_version" \
    --iteration "$ITERATION" \
    --post-install post-install-apisix-runtime.sh \
    --description "APISIX's OpenResty distribution." \
    --license "ASL 2.0" \
    -C /tmp/build/output \
    -p /output \
    --url 'http://apisix.apache.org/' \
    --conflicts openresty \
    --config-files usr/lib/systemd/system/openresty.service \
    --prefix=/usr/local

PACKAGE_ARCH="amd64"
if [[ $ARCH == "arm64" ]] || [[ $ARCH == "aarch64" ]]; then
    PACKAGE_ARCH="arm64"
fi

if [ -n "$dev_dir" ]; then
    # The headers only fit the runtime build they come from: depend on that
    # exact version.
    if [ "$PACKAGE_TYPE" == "deb" ]; then
        runtime_dep="$artifact = $pkg_version-$ITERATION"
    else
        runtime_dep="$artifact = $pkg_version"
    fi
    fpm -f -s dir -t "$PACKAGE_TYPE" \
        --"$PACKAGE_TYPE"-dist "$dist" \
        -n "${artifact}-dev" \
        -a "$(uname -i)" \
        -v "$pkg_version" \
        --iteration "$ITERATION" \
        -d "$runtime_dep" \
        --description "Headers and build metadata for building nginx dynamic modules against $artifact $RUNTIME_VERSION." \
        --license "ASL 2.0 and others, see /usr/local/openresty/dev/LICENSES" \
        -C "$dev_dir" \
        -p /output \
        --url 'http://apisix.apache.org/' \
        --prefix=/usr/local

    # The same tree as an archive, for CI jobs that do not install packages.
    tar -C "$dev_dir/openresty" -czf \
        /output/"${artifact}"-dev_"${pkg_version}"-"${ITERATION}"~"${dist}"_"${PACKAGE_ARCH}".tar.gz dev
fi

if [ "$PACKAGE_TYPE" == "deb" ]; then
    # Rename deb file with adding $DIST section
    for name in "$artifact" ${dev_dir:+"${artifact}-dev"}; do
        mv /output/"${name}"_"${pkg_version}"-"${ITERATION}"_"${PACKAGE_ARCH}".deb /output/"${name}"_"${pkg_version}"-"${ITERATION}"~"${dist}"_"${PACKAGE_ARCH}".deb
    done
fi
