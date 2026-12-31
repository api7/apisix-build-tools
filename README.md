## Prerequisites

- Docker
- fpm
- Make
- rpm (if your host system is Ubuntu, should install rpmbuild by `sudo apt-get install rpm`)

## Parameters
| Parameter       | Required | Description                                                                                                                                                                       | Example                              |
|-----------------|----------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------------------------|
| type            | True     | it can be `deb` or `rpm` or `apk`                                                                                                                                                 | type=rpm                             |
| app             | True     | it can be `apisix`, `dashboard`, `apisix-base`, `apisix-runtime` or `openssl-fips-provider`                                                                                       | app=apisix                           |
| checkout        | True     | the code branch or tag of the app which you want to package                                                                                                                       | checkout=2.1 or checkout=v2.1        |
| version         | True     | the version of the package                                                                                                                                                        | version=10.10                        |
| local_code_path | False    | the path of local code diretory of apisix or dashboard, which depends on the app parameter                                                                                        | local_code_path=/home/vagrant/apisix |
| openresty       | False    | the openresty type that apisix depends on, its value can be `openresty`, `apisix-base` or `apisix-runtime`, the default is `openresty`                                            | openresty=apisix-base                |
| artifact        | False    | the final name of the generated artifact, if not specified, this will be the same as `app`                                                                                        | artifact=apisix                      |
| image_base      | False    | the environment for packaging, if type is `rpm` the default image_base is `centos`, if type is `deb` the default image_base is `ubuntu`                                           | image_base=centos                    |
| image_tag       | False    | the environment for packaging, it's value can be `16.04\|18.04\|20.04\|6\|7\|8`, if type is `rpm` the default image_tag is `7`, if type is `deb` the default image_tag is `20.04` | image_tag=7                          |
| buildx          | False    | if `True`, use buildx to build docker images, which may speed up GitHub Actions                                                                                                   | buildx=True                          |

## Example

### build APISIX

Packaging a Centos 7 package of Apache APISIX
```sh
make package type=rpm app=apisix version=2.2 checkout=2.2 image_base=centos image_tag=7
ls output/
apisix-2.2-0.el7.x86_64.rpm
```
or just leave `image_base` and `image_tag` as the default values.
```
make package type=rpm app=apisix version=2.2 checkout=2.2
ls output/
apisix-2.2-0.el7.x86_64.rpm
```

Packaging a Centos 8 package of Apache APISIX
```sh
make package type=rpm app=apisix version=2.2 checkout=2.2 image_base=centos image_tag=8
ls output/
apisix-2.2-0.el8.x86_64.rpm
```

Packaging an Ubuntu 20.04 package of Apache APISIX
```sh
make package type=deb app=apisix version=2.2 checkout=2.2
ls output/
apisix_2.2-0~ubuntu20.04_amd64.deb
```

### build dashboard

Packaging a Centos 7 package of Apache APISIX Dashboard
```sh
make package type=rpm app=dashboard version=2.4 checkout=v2.4 image_base=centos image_tag=7
ls output/
apisix-dashboard-2.4-0.el7.x86_64.rpm
```

Packaging an Ubuntu 20.04 package of Apache APISIX Dashboard
```sh
make package type=deb app=dashboard version=2.2 checkout=2.2
ls output/
apisix-dashboard_2.2-0~ubuntu20.04_amd64.deb
```

### build apisix-base

Packaging a Centos 7 package of APISIX's OpenResty distribution
```sh
make package type=rpm app=apisix-base version=1.0.0 image_base=centos image_tag=7
ls output/
apisix-base-1.0.0-0.el7.x86_64.rpm
```

Packaging an Ubuntu 20.04 package of Apache APISIX's OpenResty distribution
```sh
make package type=deb app=apisix-base version=1.0.0
ls output/
apisix-base_1.0.0-0~ubuntu20.04_amd64.deb
```

Packaging an Alpine docker image of Apache APISIX's OpenResty distribution
```sh
make package version=1.19.3.2.1 image_base=alpine image_tag=3.12 app=apisix-base type=apk
docker images
REPOSITORY               TAG         
apache/apisix-base-apk   1.19.3.2.1   
```

### build APISIX-runtime

Packaging a Centos 7 package of APISIX's OpenResty distribution
```sh
make package type=rpm app=apisix-runtime version=1.0.0 image_base=centos image_tag=7
ls output/
apisix-runtime-1.0.0-0.el7.x86_64.rpm
```

Packaging an Ubuntu 20.04 package of Apache APISIX's OpenResty distribution
```sh
make package type=deb app=apisix-runtime version=1.0.0
ls output/
apisix-runtime_1.0.0-0~ubuntu20.04_amd64.deb
```

The packages contain the license and notice texts of every linked or bundled
component in `/usr/local/openresty/licenses`, with an `index.tsv` that lists the
components and their versions. `collect-runtime-licenses.sh` takes them from the
source trees of the build, and the build fails when a component has none.

### build openssl-fips-provider

Packaging the OpenSSL FIPS provider for `apisix-runtime`. It is built from the
unmodified source of a CMVP validated OpenSSL version, which is pinned in
`build-openssl-fips-provider.sh` independently of the OpenSSL bundled in
`apisix-runtime`.
```sh
make package type=deb app=openssl-fips-provider image_base=debian image_tag=bookworm-slim
ls output/
openssl-fips-provider_3.5.9-0~debianbookworm-slim_amd64.deb
```

Installing the package turns FIPS on for `apisix-runtime`, and removing it turns
FIPS off. Restart nginx afterwards. To check which providers are in use:
```sh
/usr/local/openresty/openssl3/bin/openssl list -providers
```

The package has its own releases, because it does not depend on the version of
`apisix-runtime`. Publishing a release builds, tests and uploads it. The tag is
the pinned OpenSSL version and the package iteration; raise the iteration when
only the packaging changes:
```sh
gh release create openssl-fips-provider/3.5.9-0 --latest=false --title openssl-fips-provider/3.5.9-0 --notes "..."
```

### ngx_http_ffi_client

`ngx_http_ffi_client` is the C HTTP client the AI plugins use for outbound LLM
requests. The version is pinned by `ngx_http_ffi_client_ver` in
`build-apisix-runtime.sh`, as it is for every other module. Set it to build
against a different tag or branch:

```sh
ngx_http_ffi_client_ver=v0.2.0 \
  make package type=deb app=apisix-runtime version=1.0.0
```

## Details

- `Makefile` the entrance of the packager
- `dockerfiles` directory for dockerfiles
- `output` directory for packages
