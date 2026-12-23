#!/bin/bash
# Build the macOS host tool from the OpenHarmony 7.0 release, independently
# of DevEco Studio. Only the build machine needs access to the source archives.
set -euo pipefail
cd "$(dirname "$0")/.."
resources=${1:?Expected the application Resources directory}
arch=$(uname -m)
case "$arch" in
    arm64|x86_64) ;;
    *) echo "不支持的 HDC 架构 $arch" >&2; exit 1 ;;
esac
cache="$PWD/.build/hdc"
recipe=$(shasum -a 256 scripts/build-hdc.sh | awk '{print $1}')
product="$cache/$arch-$recipe"
mkdir -p "$cache/downloads"

embed() {
    install -m 755 "$product/hdc" "$product/libusb-1.0.0.dylib" "$resources/"
    ditto "$product/HDC-Licenses" "$resources/HDC-Licenses"
    for binary in "$resources/hdc" "$resources/libusb-1.0.0.dylib"; do
        lipo "$binary" -verify_arch "$arch"
        codesign --verify --strict "$binary"
    done
    env -i PATH=/usr/bin:/bin "$resources/hdc" -v | grep -F '3.2.0f'
}
if [[ -f "$product/checksums" ]] && (cd "$product" && shasum -a 256 -c checksums >/dev/null); then
    embed
    exit 0
fi

work=$(mktemp -d "$cache/build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
out="$work/product"
notices="$out/HDC-Licenses"
mkdir -p "$notices"
export MACOSX_DEPLOYMENT_TARGET=13.0

source_archive() {
    local name="$1" url="$2" digest="$3" file="$cache/downloads/$3"
    if [[ ! -f "$file" ]] || [[ $(shasum -a 256 "$file" | awk '{print $1}') != "$digest" ]]; then
        echo "下载 HDC 构建依赖 $name"
        curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 20 \
            --max-time 600 "$url" -o "$work/archive"
        if [[ $(shasum -a 256 "$work/archive" | awk '{print $1}') != "$digest" ]]; then
            echo "$name 源码校验失败" >&2
            exit 1
        fi
        mv "$work/archive" "$file"
    fi
    mkdir "$work/$name"
    tar -xf "$file" --strip-components=1 -C "$work/$name"
    printf '%s  %s\n%s\n\n' "$name" "$digest" "$url" >> "$notices/SOURCES.txt"
    if [[ "$name" == libusb ]]; then
        cp "$file" "$notices/libusb-1.0.30.tar.bz2"
    fi
}

source_archive hdc https://codeload.github.com/openharmony/developtools_hdc/tar.gz/8ae22770c5d7758808ef7499b6957fcdb92d7fb4 \
    49f6960dd2e6381028617c745829eace2ff218a8aa7ac802013a601560f50a30
source_archive securec https://codeload.github.com/openharmony/third_party_bounds_checking_function/tar.gz/61baa7a3eb9347efca58397d1d0504faa96d79f0 \
    f0e1539c13812672d52144427eb7ddb0c7db03661aa274b473bdbae44a356dd3
source_archive libusb https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2 \
    fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
source_archive libuv https://dist.libuv.org/dist/v1.53.0/libuv-v1.53.0.tar.gz \
    cb0d6dd2128d5a95bd242c6cc982a24fe608fa93da57b6b4ec763b0018c53e64
source_archive lz4 https://codeload.github.com/lz4/lz4/tar.gz/refs/tags/v1.11.1 \
    683fed08a844ad012196381e40badf80c0bbe4962959761416d41c9e67d77ec7
source_archive openssl https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz \
    809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03

echo "构建 OpenHarmony HDC 3.2.0f ($arch)"
(
    cd "$work"
    cat <<'NOTICE'
OpenHarmony Device Connector 3.2.0f (OpenHarmony 7.0)
Copyright (C) 2021-2026 Huawei Device Co., Ltd.
Bounds Checking Function
Copyright (c) Huawei Technologies Co., Ltd. 2014-2021. All rights reserved.
OpenSSL 3.5.10
Copyright (c) 1998-2026 The OpenSSL Project Authors
Copyright (c) 1995-1998 Eric A. Young, Tim J. Hudson

The HDC executable dynamically links libusb 1.0.30 (LGPL 2.1 or later).
The unmodified libusb source archive is provided in this directory.
To rebuild, extract it, enter the extracted directory and run
bash /path/to/build-libusb.sh. Place the resulting library next to a
standalone copy of hdc. Source URLs and checksums are in SOURCES.txt.
NOTICE
    for license in hdc/LICENSE securec/LICENSE libuv/LICENSE libuv/LICENSE-extra \
                   lz4/lib/LICENSE openssl/LICENSE.txt libusb/COPYING; do
        printf '\n===== %s =====\n' "$license"
        cat "$license"
    done
) > "$notices/NOTICE.txt"

# Use the upstream Xcode configuration, keeping libusb replaceable and its
# corresponding source and build command alongside the license.
cat > "$notices/build-libusb.sh" <<'BUILD_USB'
#!/bin/bash
set -eu
# Run in the extracted libusb-1.0.30 source directory.
export MACOSX_DEPLOYMENT_TARGET=13.0
clang -O2 -dynamiclib -IXcode -Ilibusb -fvisibility=hidden \
    -install_name @loader_path/libusb-1.0.0.dylib -o libusb-1.0.0.dylib \
    libusb/{core,descriptor,hotplug,io,strerror,sync}.c \
    libusb/os/{events_posix,threads_posix,darwin_usb}.c \
    -framework CoreFoundation -framework IOKit -framework Security -lobjc
BUILD_USB
(cd "$work/libusb" && bash "$notices/build-libusb.sh")
mv "$work/libusb/libusb-1.0.0.dylib" "$out/"
(
    cd "$work/openssl"
    /usr/bin/perl ./Configure "darwin64-$arch-cc" no-shared no-tests no-module -mmacosx-version-min=13.0 &&
        make -j6 build_libs
) > "$work/openssl.log" 2>&1 || { tail -20 "$work/openssl.log" >&2; exit 1; }
(
    cd "$work/libuv"
    clang -O2 -fno-strict-aliasing -Iinclude -Isrc -D_DARWIN_UNLIMITED_SELECT=1 \
        -D_DARWIN_USE_64_BIT_INODE=1 -c src/*.c \
        src/unix/{async,core,dl,fs,getaddrinfo,getnameinfo,loop-watcher,loop,pipe,poll,process}.c \
        src/unix/{random-devurandom,signal,stream,tcp,thread,tty,udp,proctitle,bsd-ifaddrs,kqueue}.c \
        src/unix/{random-getentropy,darwin-proctitle,darwin,fsevents}.c
    ar rcs libuv.a ./*.o
)
(cd "$work/securec" && clang -O2 -Iinclude -c src/*.c && ar rcs libsecurec.a ./*.o)
(cd "$work/lz4/lib" && clang -O2 -c lz4.c lz4hc.c lz4frame.c xxhash.c && ar rcs liblz4.a ./*.o)
(
    cd "$work/hdc"
    # Generate the wire-structure digest from the exact pinned header order.
    # The upstream input list need not end with a newline.
    digest=$(
        while IFS= read -r file || [[ -n "$file" ]]; do
            LC_ALL=C awk '
                { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
                active {
                    print
                    if (index($0, "{")) opens++
                    if (index($0, "}")) closes++
                    if (opens && opens == closes) active = opens = closes = 0
                }
                /struct/ {
                    active = 1
                    print
                    if (index($0, "{")) opens++
                }
            ' ".$file"
        done < scripts/file_path.cfg | shasum -a 256 | cut -c1-16
    )
    [[ "$digest" == 73c487f8b34a2ba5 ]] || { echo "HDC 协议摘要不匹配" >&2; exit 1; }
    printf '#ifndef HDC_HASH_GEN_H\n#define HDC_HASH_GEN_H\n\n#include <stdio.h>\n#define HDC_MSG_HASH "%s"\n\n#endif\n' \
        "$digest" > hdc_hash_gen.h
    # Match the host and common source lists in this pinned release's BUILD.gn.
    sed -n '/^hdc_common_sources = \[/,/^\]/p; /"src\/host\/client.cpp"/,/"src\/host\/translate.cpp"/p' BUILD.gn \
        | cut -d'"' -f2 | grep '^src/' > sources
    printf '%s\n' src/host/host_uart.cpp src/common/uart.cpp >> sources
    xargs -P 6 -n 1 bash -c '
        clang++ -std=c++17 -Os -Wno-c++11-narrowing -I. -Isrc/common -I../libusb -I../libusb/libusb \
            -I../libuv/include -I../securec/include -I../openssl/include -I../lz4/lib \
            -DHOST_MAC -DHDC_HOST -DHARMONY_PROJECT -DUSE_CONFIG_UV_THREADS -DSIZE_THREAD_POOL=128 \
            -DOPENSSL_SUPPRESS_DEPRECATED -DHDC_SUPPORT_ENCRYPT_TCP -DMEMORY_POOL_ENABLE -DHDC_SUPPORT_UART \
            -c "$1" -o "$1.o"' compile-hdc < sources
    clang++ -Wl,-dead_strip -o "$out/hdc" src/{common,host,host/subserver}/*.cpp.o \
        ../securec/libsecurec.a ../lz4/lib/liblz4.a ../libuv/libuv.a \
        ../openssl/libssl.a ../openssl/libcrypto.a "$out/libusb-1.0.0.dylib" \
        -framework CoreFoundation -framework Security
)
(
    cd "$out"
    strip -x hdc
    codesign --force --sign - libusb-1.0.0.dylib
    codesign --force --sign - hdc
    shasum -a 256 hdc libusb-1.0.0.dylib HDC-Licenses/* > checksums
)
mkdir -p "$product"
ditto "$out" "$product"
embed
