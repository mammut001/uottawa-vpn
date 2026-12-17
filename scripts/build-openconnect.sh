#!/bin/bash
# Builds the openconnect that ships inside the app: one universal Mach-O, macOS 14+,
# OpenSSL linked statically, nothing needed beyond what macOS provides.
#
#   scripts/build-openconnect.sh [download-dir]
#
# Output: vendor/openconnect/{openconnect,LICENSE.openconnect,LICENSE.openssl}
# Source tarballs are taken from download-dir if present there, otherwise downloaded,
# and are checked against the SHA-256 sums below either way. Needs Xcode command line tools.
set -euo pipefail

OC_VERSION=9.21
OC_SHA256=5b32369467db6e5f317aa1ed12cfcbb81ed00bdbc765450b6bfcbdc300944a58
OC_URL=https://www.infradead.org/openconnect/download/openconnect-$OC_VERSION.tar.gz
SSL_VERSION=3.5.10
SSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
SSL_URL=https://github.com/openssl/openssl/releases/download/openssl-$SSL_VERSION/openssl-$SSL_VERSION.tar.gz

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/vendor/openconnect"
work=$(mktemp -d "${TMPDIR:-/tmp}/build-openconnect.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
downloads=${1:-$work}
jobs=$(sysctl -n hw.ncpu)
sdk=$(xcrun --show-sdk-path)
min=14.0

fetch() { # url sha256
  local file="$downloads/$(basename "$1")"
  [ -f "$file" ] || curl -sSfL -o "$file" "$1"
  echo "$2  $file" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $file" >&2; exit 1; }
}
run() { # label, command...
  local label=$1; shift
  echo "==> $label"
  "$@" > "$work/step.log" 2>&1 || { tail -40 "$work/step.log" >&2; echo "failed: $label" >&2; exit 1; }
}

# configure insists on a pkg-config binary but needs nothing from it: every library is
# passed in through the environment below.
pkgconfig="$work/pkg-config"
printf '%s\n' '#!/bin/sh' 'case "$1" in --atleast-pkgconfig-version) exit 0 ;; --version) echo 0.29; exit 0 ;; esac' 'exit 1' > "$pkgconfig"
chmod +x "$pkgconfig"

fetch "$SSL_URL" "$SSL_SHA256"
fetch "$OC_URL" "$OC_SHA256"

slices=()
for arch in arm64 x86_64; do
  prefix="$work/prefix-$arch"
  mkdir -p "$work/$arch"
  tar -xzf "$downloads/openssl-$SSL_VERSION.tar.gz" -C "$work/$arch"
  tar -xzf "$downloads/openconnect-$OC_VERSION.tar.gz" -C "$work/$arch"

  cd "$work/$arch/openssl-$SSL_VERSION"
  # openssldir: macOS's own root-owned CA bundle lives at /private/etc/ssl/cert.pem.
  # No config autoloading, modules or engines: this runs as root and must not load anything.
  run "openssl $arch configure" env MACOSX_DEPLOYMENT_TARGET=$min ./Configure "darwin64-$arch-cc" \
    no-shared no-tests no-docs no-apps no-module no-dso no-engine no-autoload-config no-legacy \
    --prefix="$prefix" --libdir=lib --openssldir=/private/etc/ssl "-mmacosx-version-min=$min"
  run "openssl $arch build" make -j"$jobs" build_libs
  run "openssl $arch install" make install_dev

  cd "$work/$arch/openconnect-$OC_VERSION"
  host=$arch-apple-darwin
  [ "$arch" = arm64 ] && host=aarch64-apple-darwin
  run "openconnect $arch configure" env MACOSX_DEPLOYMENT_TARGET=$min \
    CC="clang -arch $arch -mmacosx-version-min=$min" \
    PKG_CONFIG="$pkgconfig" \
    OPENSSL_CFLAGS="-I$prefix/include" OPENSSL_LIBS="-L$prefix/lib -lssl -lcrypto" \
    LIBXML2_CFLAGS="-I$sdk/usr/include/libxml2" LIBXML2_LIBS="-lxml2" \
    ZLIB_CFLAGS=" " ZLIB_LIBS="-lz" \
    ./configure --build="$(/bin/sh ./config.guess)" --host="$host" \
      --disable-shared --enable-static --disable-nls --disable-docs \
      --without-gnutls --with-openssl --with-builtin-json \
      --without-stoken --without-libpcsclite --without-libpskc --without-gssapi \
      --without-lz4 --without-libproxy --without-java \
      --with-vpnc-script=/var/empty/vpnc-script
  run "openconnect $arch build" make -j"$jobs" openconnect
  strip -x openconnect
  slices+=("$PWD/openconnect")
  cp COPYING.LGPL "$work/LICENSE.openconnect"
  cp "../openssl-$SSL_VERSION/LICENSE.txt" "$work/LICENSE.openssl"
done

mkdir -p "$out"
lipo -create "${slices[@]}" -output "$out/openconnect"
cp "$work/LICENSE.openconnect" "$work/LICENSE.openssl" "$out/"
echo "==> $out/openconnect"
lipo -archs "$out/openconnect"
otool -L "$out/openconnect"
