#!/usr/bin/env bash
# Usage: smoke-test.sh <apisix-runtime deb> <openssl-fips-provider deb>
# Runs as root in a disposable Debian container.
set -euo pipefail

prefix=/usr/local/openresty
ssl_dir=$prefix/openssl3/ssl
openssl=$prefix/openssl3/bin/openssl
nginx=$prefix/nginx/sbin/nginx

fail() { echo "FAIL: $*" >&2; exit 1; }
providers() { "$openssl" list -providers | sed -n 's/^  \([a-z]*\)$/\1/p' | sort | xargs; }
md5() { echo test | "$openssl" md5 >/dev/null 2>&1; }

apt-get update
apt-get install -y "$1"
cp "$ssl_dir/openssl.cnf" /tmp/openssl.cnf.orig

echo "== a failed installation leaves openssl.cnf in place"
conflict=$(mktemp -d)
mkdir -p "$conflict/DEBIAN" "$conflict$prefix/openssl3/lib/ossl-modules"
touch "$conflict$prefix/openssl3/lib/ossl-modules/fips.so"
printf '%s\n' "Package: conflict" "Version: 1" "Architecture: all" "Maintainer: test" "Description: test" \
    > "$conflict/DEBIAN/control"
dpkg-deb --build "$conflict" /tmp/conflict.deb >/dev/null
dpkg -i /tmp/conflict.deb >/dev/null
! dpkg -i "$2" || fail "the installation did not fail"
cmp "$ssl_dir/openssl.cnf" /tmp/openssl.cnf.orig || fail "openssl.cnf is not restored after a failed installation"
dpkg -P conflict >/dev/null

echo "== installing the package turns FIPS on"
apt-get install -y "$2"
"$openssl" list -providers
[ "$(providers)" = "base fips" ] || fail "unexpected providers: $(providers)"
echo test | "$openssl" sha256 >/dev/null || fail "sha256 is unavailable"
! md5 || fail "md5 is still available"
! "$openssl" genpkey -algorithm X25519 >/dev/null 2>&1 || fail "an unapproved algorithm of fips.so is available"

echo "== TLS handshakes with nginx"
work=$(mktemp -d)
"$openssl" req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost -config /dev/null \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
cat > "$work/nginx.conf" <<EOF
pid $work/nginx.pid;
events {}
http {
    access_log off;
    server {
        listen 127.0.0.1:9443 ssl;
        ssl_certificate $work/cert.pem;
        ssl_certificate_key $work/key.pem;
    }
}
EOF
"$nginx" -p "$work" -e stderr -c "$work/nginx.conf"
# the client reads no configuration file, so it runs with the default provider
handshake() { OPENSSL_CONF=/dev/null "$openssl" s_client -connect 127.0.0.1:9443 -groups "$1" </dev/null 2>&1 | grep -q '^New, TLSv1.3'; }
for group in X25519MLKEM768 P-256; do
    handshake "$group" || fail "handshake with $group"
done
! handshake X25519 || fail "handshake with X25519 is accepted"
"$nginx" -p "$work" -e stderr -c "$work/nginx.conf" -s stop

echo "== nginx refuses to start when the provider cannot be loaded"
for file in "$prefix/openssl3/lib/ossl-modules/fips.so" "$ssl_dir/fipsmodule.cnf"; do
    mv "$file" "$file.bak"
    ! "$nginx" -p "$work" -e stderr -c "$work/nginx.conf" -t || fail "nginx starts without $file"
    mv "$file.bak" "$file"
done

echo "== reinstalling the package restores fipsmodule.cnf"
rm "$ssl_dir/fipsmodule.cnf"
apt-get install -y --reinstall "$2" >/dev/null
[ "$(providers)" = "base fips" ] || fail "unexpected providers: $(providers)"

echo "== reinstalling apisix-runtime leaves FIPS on"
apt-get install -y --reinstall "$1" >/dev/null
[ "$(providers)" = "base fips" ] || fail "unexpected providers: $(providers)"

echo "== removing the package turns FIPS off"
apt-get remove -y openssl-fips-provider >/dev/null
[ "$(providers)" = default ] || fail "unexpected providers: $(providers)"
md5 || fail "md5 is unavailable"
cmp "$ssl_dir/openssl.cnf" /tmp/openssl.cnf.orig || fail "openssl.cnf is not restored"

echo "OK"
