#!/bin/bash
# Builds "dist/uOttawa VPN.app".
#   scripts/build-app.sh            release build
#   CONFIG=debug scripts/build-app.sh
#   SIGN_IDENTITY=- scripts/build-app.sh   force ad-hoc signing
#   RELEASE=1 scripts/build-app.sh         universal binary, secure timestamp (for notarization)
#
# If scripts/build-openconnect.sh has been run and a Developer ID is available, openconnect
# is bundled into the app. Otherwise the app uses a Homebrew openconnect at run time.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

config=${CONFIG:-release}
app="$root/dist/uOttawa VPN.app"

build=(swift build -c "$config" --product UOttawaVPN)
timestamp=--timestamp=none
if [ -n "${RELEASE:-}" ]; then
  build+=(--arch arm64 --arch x86_64)
  timestamp=--timestamp
fi
"${build[@]}"
bin=$("${build[@]}" --show-bin-path)/UOttawaVPN

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/UOttawaVPN"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
for lproj in Resources/*.lproj; do
  cp -R "$lproj" "$app/Contents/Resources/"
done

identity=${SIGN_IDENTITY:-}
if [ -z "$identity" ]; then
  # First Developer ID in the keychain, if there is one.
  identity=$(security find-identity -v -p codesigning \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1 || true)
  [ -n "$identity" ] || identity=-
fi

helper=vendor/openconnect/openconnect
if [ -f "$helper" ] && [ "$identity" != "-" ]; then
  mkdir -p "$app/Contents/Helpers"
  cp "$helper" "$app/Contents/Helpers/openconnect"
  cp Resources/vpnc-script "$app/Contents/Resources/"
  cp -R Resources/licenses "$app/Contents/Resources/"
  codesign --force --options runtime "$timestamp" --identifier io.github.mammut001.uottawavpn.openconnect \
    --sign "$identity" "$app/Contents/Helpers/openconnect"
elif [ -n "${RELEASE:-}" ]; then
  echo "A release needs the bundled openconnect (scripts/build-openconnect.sh) and a Developer ID." >&2
  exit 1
fi

codesign --force --options runtime "$timestamp" --sign "$identity" "$app"
codesign --verify --strict "$app"
if [ "$identity" = "-" ]; then
  echo "Built $app (ad-hoc signed)"
else
  echo "Built $app (signed: $identity)"
fi
