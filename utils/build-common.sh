#!/usr/bin/env bash
set -euo pipefail
set -x

ARCH=${ARCH:-`(uname -m | tr '[:upper:]' '[:lower:]')`}
BUILD_PATH=${BUILD_PATH:-`pwd`}

build_apisix_base_rpm() {
    dnf install -y yum-utils
    yum -y install --disablerepo=* --enablerepo=ubi-9-appstream-rpms --enablerepo=ubi-9-baseos-rpms gcc gcc-c++ patch wget git make sudo xz

    command -v gcc
    gcc --version

    yum-config-manager --add-repo https://openresty.org/package/centos/openresty.repo
    yum -y install openresty-openssl111-devel openresty-pcre-devel openresty-zlib-devel

    export_apisix_base_openresty_variables
    ${BUILD_PATH}/build-apisix-base.sh
}

build_apisix_base_deb() {
    arch_path=""
    if [[ $ARCH == "arm64" ]] || [[ $ARCH == "aarch64" ]]; then
        arch_path="arm64/"
    fi
    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y sudo git libreadline-dev lsb-release libssl-dev perl build-essential
    DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends wget gnupg ca-certificates
    wget -O - https://openresty.org/package/pubkey.gpg | apt-key add -
    wget -O - http://repos.apiseven.com/pubkey.gpg | apt-key add -

    if [[ $IMAGE_BASE == "ubuntu" ]]; then
        echo "deb http://openresty.org/package/${arch_path}ubuntu $(lsb_release -sc) main" | tee /etc/apt/sources.list.d/openresty.list
    fi

    if [[ $IMAGE_BASE == "debian" ]]; then
        echo "deb http://openresty.org/package/${arch_path}debian $(lsb_release -sc) openresty" | tee /etc/apt/sources.list.d/openresty.list
    fi

    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y openresty-openssl111-dev openresty-pcre-dev openresty-zlib-dev

    export_apisix_base_openresty_variables
    # fix OR_PREFIX
    if [[ $build_latest == "latest" ]]; then
        unset OR_PREFIX
    fi
    ${BUILD_PATH}/build-apisix-base.sh ${build_latest}
}

build_apisix_base_apk() {
    export_apisix_base_openresty_variables
    ${BUILD_PATH}/build-apisix-base.sh
}

# runtime 2.x (Apache APISIX v4) has its own recipe; other versions are 1.x.
runtime_build_script() {
    case "${runtime_version:-0}" in
        2.*) echo "${BUILD_PATH}/build-apisix-runtime-2.sh" ;;
        *)   echo "${BUILD_PATH}/build-apisix-runtime.sh" ;;
    esac
}

build_apisix_runtime_rpm() {
    if [[ "$IMAGE_BASE" == "rockylinux" || "$IMAGE_BASE" == "centos" ]]; then
        # RHEL/Rocky/CentOS el8/el9 toolchain. perl-core provides the core
        # modules OpenSSL's Configure needs (FindBin, Pod::Usage, ...); the
        # granular perl-FindBin is hidden by modular filtering on el8.
        # perl-App-cpanminus (cpanm, from EPEL) is required by
        # build-apisix-runtime.sh.
        yum install -y epel-release || true
        yum install -y --allowerasing \
            sudo git patch readline-devel perl-core perl-IPC-Cmd perl-App-cpanminus \
            gcc gcc-c++ make xz curl wget gnupg2 ca-certificates which tar findutils yum-utils
    else
        # UBI (default)
        dnf install -y yum-utils
        yum -y install --disablerepo=* --enablerepo=ubi-9-appstream-rpms --enablerepo=ubi-9-baseos-rpms gcc gcc-c++ patch wget git make sudo xz cpanminus
    fi

    command -v gcc
    gcc --version

    # OpenResty signs el8 packages with the legacy (SHA1) key and el9+ packages
    # with the new pubkey2 (RSA/SHA256). el8's crypto policy still accepts SHA1
    # but el9's rejects it, so pick the matching repo to keep GPG verification on.
    if [[ "$IMAGE_TAG" == "8" ]]; then
        yum-config-manager --add-repo https://openresty.org/package/centos/openresty.repo
    else
        yum-config-manager --add-repo https://openresty.org/package/centos/openresty2.repo
    fi
    yum -y install openresty-pcre-devel openresty-zlib-devel

    export_openresty_variables
    "$(runtime_build_script)"
}

build_apisix_runtime_deb() {
    arch_path=""
    if [[ $ARCH == "arm64" ]] || [[ $ARCH == "aarch64" ]]; then
        arch_path="arm64/"
    fi
    DEBIAN_FRONTEND=noninteractive apt-get update --fix-missing
    DEBIAN_FRONTEND=noninteractive apt-get install -y sudo git libreadline-dev lsb-release libssl-dev perl build-essential gcc g++ xz-utils curl cpanminus
    DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends wget gnupg ca-certificates 
    wget -O - https://openresty.org/package/pubkey.gpg | apt-key add -

    if [[ $IMAGE_BASE == "ubuntu" ]]; then
        echo "deb http://openresty.org/package/${arch_path}ubuntu $(lsb_release -sc) main" | tee /etc/apt/sources.list.d/openresty.list
    fi

    if [[ $IMAGE_BASE == "debian" ]]; then
        echo "deb http://openresty.org/package/${arch_path}debian $(lsb_release -sc) openresty" | tee /etc/apt/sources.list.d/openresty.list
    fi

    DEBIAN_FRONTEND=noninteractive apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y openresty-pcre-dev openresty-zlib-dev

    export_openresty_variables
    # fix OR_PREFIX
    if [[ $build_latest == "latest" ]]; then
        unset OR_PREFIX
    fi
    "$(runtime_build_script)" ${build_latest}
}

build_apisix_runtime_apk() {
    export_openresty_variables
    "$(runtime_build_script)"
}

export_openresty_variables() {
    export openssl_prefix=/usr/local/openresty/openssl3
    export zlib_prefix=/usr/local/openresty/zlib
    export pcre_prefix=/usr/local/openresty/pcre
    export OR_PREFIX=/usr/local/openresty

    export cc_opt="-DNGX_LUA_ABORT_AT_PANIC -I${zlib_prefix}/include -I${pcre_prefix}/include -I${openssl_prefix}/include"
    export ld_opt="-L${zlib_prefix}/lib -L${pcre_prefix}/lib -L${openssl_prefix}/lib -Wl,-rpath,${zlib_prefix}/lib:${pcre_prefix}/lib:${openssl_prefix}/lib"
}

export_apisix_base_openresty_variables() {
    export openssl_prefix=/usr/local/openresty/openssl111
    export zlib_prefix=/usr/local/openresty/zlib
    export pcre_prefix=/usr/local/openresty/pcre
    export OR_PREFIX=/usr/local/openresty

    export cc_opt="-DNGX_LUA_ABORT_AT_PANIC -I${zlib_prefix}/include -I${pcre_prefix}/include -I${openssl_prefix}/include"
    export ld_opt="-L${zlib_prefix}/lib -L${pcre_prefix}/lib -L${openssl_prefix}/lib -Wl,-rpath,${zlib_prefix}/lib:${pcre_prefix}/lib:${openssl_prefix}/lib"
}

case_opt=$1

case ${case_opt} in
build_apisix_base_rpm)
    build_apisix_base_rpm
    ;;
build_apisix_base_deb)
    build_apisix_base_deb
    ;;
build_apisix_base_apk)
    build_apisix_base_apk
    ;;
build_apisix_runtime_rpm)
    build_apisix_runtime_rpm
    ;;
build_apisix_runtime_deb)
    build_apisix_runtime_deb
    ;;
build_apisix_runtime_apk)
    build_apisix_runtime_apk
    ;;
esac
