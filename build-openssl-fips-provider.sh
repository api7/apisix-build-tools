#!/usr/bin/env bash
set -euo pipefail
set -x

# The FIPS provider is versioned independently of the OpenSSL bundled in
# apisix-runtime: only a version listed on a CMVP certificate is validated
# (3.5.9: certificate #5586). Do not bump it along with OPENSSL_VERSION.
OPENSSL_FIPS_VERSION=${OPENSSL_FIPS_VERSION:-"3.5.9"}
OPENSSL_FIPS_SHA256=${OPENSSL_FIPS_SHA256:-"603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a"}

ITERATION=${ITERATION:-0}
DIST=${DIST:?DIST is required, e.g. debianbookworm-slim}
OUTPUT_DIR=${OUTPUT_DIR:-/output}
OPENSSL_PREFIX=/usr/local/openresty/openssl3

src_dir=$PWD
arch=$(dpkg --print-architecture)
if [ "$arch" != amd64 ]; then
    echo "ERROR: the certificate covers no Linux environment on $arch" >&2
    exit 1
fi
pkg_name=openssl-fips-provider
workdir=$(mktemp -d)
pkg_root=$workdir/pkg

cd "$workdir"
tarball=openssl-${OPENSSL_FIPS_VERSION}.tar.gz
wget --no-verbose --tries=3 "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_FIPS_VERSION}/${tarball}"
echo "${OPENSSL_FIPS_SHA256}  ${tarball}" | sha256sum -c -
tar -xzf "$tarball"

# The security policy fixes the build commands: unmodified source, no option
# other than enable-fips, and no stripping of the resulting module.
cd "openssl-${OPENSSL_FIPS_VERSION}"
./Configure enable-fips
make -j"$(nproc)"
make install_fips

module=$(find /usr/local/lib* -path '*/ossl-modules/fips.so')
install -D -m 0644 "$module" "$pkg_root$OPENSSL_PREFIX/lib/ossl-modules/fips.so"
install -D -m 0644 "$src_dir/conf/openssl3/openssl-fips.cnf" "$pkg_root$OPENSSL_PREFIX/ssl/openssl.cnf"
install -D -m 0644 LICENSE.txt "$pkg_root/usr/share/doc/$pkg_name/copyright"

mkdir -p "$pkg_root/DEBIAN" "$OUTPUT_DIR"
cat > "$pkg_root/DEBIAN/control" <<EOF
Package: $pkg_name
Version: ${OPENSSL_FIPS_VERSION}-${ITERATION}
Architecture: $arch
Maintainer: API7 <support@api7.ai>
Depends: apisix-runtime | apisix-runtime-debug
Section: libs
Priority: optional
Homepage: https://github.com/api7/apisix-build-tools
Description: OpenSSL ${OPENSSL_FIPS_VERSION} FIPS provider for apisix-runtime
 Installing this package turns FIPS on for apisix-runtime, removing it turns
 FIPS off. Restart nginx afterwards.
EOF

# Take over openssl.cnf. With a diversion, the file of apisix-runtime is kept
# as openssl.cnf.default, also when apisix-runtime is upgraded later.
divert="--package $pkg_name --divert $OPENSSL_PREFIX/ssl/openssl.cnf.default --rename $OPENSSL_PREFIX/ssl/openssl.cnf"
cat > "$pkg_root/DEBIAN/preinst" <<EOF
#!/bin/sh
set -e
if [ "\$1" = install ] || [ "\$1" = upgrade ]; then
    dpkg-divert --add $divert
fi
EOF

# fipsmodule.cnf is generated on the target, as the security policy asks for.
# OPENSSL_CONF: the active openssl.cnf already includes the missing file.
cat > "$pkg_root/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
if [ "\$1" = configure ]; then
    OPENSSL_CONF=/dev/null $OPENSSL_PREFIX/bin/openssl fipsinstall -pedantic \\
        -module $OPENSSL_PREFIX/lib/ossl-modules/fips.so \\
        -out $OPENSSL_PREFIX/ssl/fipsmodule.cnf
fi
EOF

cat > "$pkg_root/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
if [ "\$1" = remove ] || [ "\$1" = purge ] || [ "\$1" = abort-install ]; then
    rm -f $OPENSSL_PREFIX/ssl/fipsmodule.cnf
    dpkg-divert --remove $divert
fi
EOF
chmod 0755 "$pkg_root/DEBIAN/preinst" "$pkg_root/DEBIAN/postinst" "$pkg_root/DEBIAN/postrm"

dpkg-deb --root-owner-group --build "$pkg_root" \
    "$OUTPUT_DIR/${pkg_name}_${OPENSSL_FIPS_VERSION}-${ITERATION}~${DIST}_${arch}.deb"
