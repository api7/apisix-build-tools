#!/usr/bin/env bash
set -euo pipefail
set -x
mkdir /output
dist=$(cat /tmp/dist)

ARCH=${ARCH:-`(uname -m | tr '[:upper:]' '[:lower:]')`}

# Determine the dependencies
dep_ldap="openldap-devel"
dep_libyaml="libyaml-devel"
if [ "$PACKAGE_TYPE" == "deb" ]
then
    # the pkg contains the so library could be libldap-2.5 or libldap-2.4-2
	dep_ldap="libldap2-dev"
    dep_libyaml="libyaml-dev"
fi
dep_pcre="pcre"
if [ "$PACKAGE_TYPE" == "deb" ]
then
	# nginx and rex_pcre use the PCRE1 bundled in /usr/local/openresty/pcre, the only system PCRE
	# library in the package is the PCRE2 that rex_pcre2 links against. Ubuntu 26.04 and Debian 13
	# have no libpcre3.
	dep_pcre="libpcre2-8-0"
fi
dep_which="which"
if [ "$PACKAGE_TYPE" == "deb" ]
then
	dep_which="debianutils"
fi
# saml-auth plugin's saml.so links libxml2 and libxslt
dep_libxml2="libxml2"
dep_libxslt="libxslt"
if [ "$PACKAGE_TYPE" == "deb" ]
then
	dep_libxslt="libxslt1.1"
fi

# Determine the min version of openresty or apisix-base
if [ "$OPENRESTY" == "apisix-base" ]
then
    min_or_version="1.21.4.1.7"
    max_or_version="1.21.5"
elif [ "$OPENRESTY" == "apisix-base-latest" ]
then
    # For CI
    OPENRESTY="apisix-base"
    min_or_version="latest"
    max_or_version="latest-1"
else
    min_or_version="1.19.3.2"
    max_or_version="1.21.5"
fi

# Determine the name of artifact
# The defaut is apisix
artifact="apisix"
if [ "$ARTIFACT" != "0" ]
then
	artifact=${ARTIFACT}
fi

if [ "$OPENRESTY" == "apisix-runtime" ]
then
    fpm -f -s dir -t "$PACKAGE_TYPE" \
        --"$PACKAGE_TYPE"-dist "$dist" \
        -n "$artifact" \
        -a "$(uname -i)" \
        -v "$PACKAGE_VERSION" \
        --iteration "$ITERATION" \
        -d "$dep_ldap" \
        -d "$dep_pcre" \
        -d "$dep_which" \
        -d "$dep_libyaml" \
        -d "$dep_libxml2" \
        -d "$dep_libxslt" \
        --post-install post-install-apisix-runtime.sh \
        --description 'Apache APISIX is a distributed gateway for APIs and Microservices, focused on high performance and reliability.' \
        --license "ASL 2.0" \
        -C /tmp/build/output/apisix \
        -p /output \
        --url 'http://apisix.apache.org/' \
        --config-files usr/lib/systemd/system/apisix.service \
        --config-files usr/lib/systemd/system/openresty.service \
        --config-files usr/local/apisix/conf/config.yaml
else
    fpm -f -s dir -t "$PACKAGE_TYPE" \
        --"$PACKAGE_TYPE"-dist "$dist" \
        -n "$artifact" \
        -a "$(uname -i)" \
        -v "$PACKAGE_VERSION" \
        --iteration "$ITERATION" \
        -d "$OPENRESTY >= $min_or_version" \
        -d "$OPENRESTY < $max_or_version" \
        -d "$dep_ldap" \
        -d "$dep_pcre" \
        -d "$dep_which" \
        -d "$dep_libxml2" \
        -d "$dep_libxslt" \
        --description 'Apache APISIX is a distributed gateway for APIs and Microservices, focused on high performance and reliability.' \
        --license "ASL 2.0" \
        -C /tmp/build/output/apisix \
        -p /output \
        --url 'http://apisix.apache.org/' \
        --config-files usr/lib/systemd/system/apisix.service \
        --config-files usr/local/apisix/conf/config.yaml
fi

PACKAGE_ARCH="amd64"
if [[ $ARCH == "arm64" ]] || [[ $ARCH == "aarch64" ]]; then
    PACKAGE_ARCH="arm64"
fi

# Rename deb file with adding $DIST section
if [ "$PACKAGE_TYPE" == "deb" ]
then
	mv /output/apisix_${PACKAGE_VERSION}-${ITERATION}_"${PACKAGE_ARCH}".deb /output/apisix_${PACKAGE_VERSION}-${ITERATION}~${dist}_"${PACKAGE_ARCH}".deb
fi
