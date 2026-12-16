#!/bin/bash
# Builds "dist/uOttawa VPN.app".
#   scripts/build-app.sh            release build
#   CONFIG=debug scripts/build-app.sh
#   SIGN_IDENTITY=- scripts/build-app.sh   force ad-hoc signing
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

config=${CONFIG:-release}
app="$root/dist/uOttawa VPN.app"

swift build -c "$config" --product UOttawaVPN
bin=$(swift build -c "$config" --show-bin-path)/UOttawaVPN

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/UOttawaVPN"
cp Resources/Info.plist "$app/Contents/Info.plist"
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

codesign --force --options runtime --timestamp=none --sign "$identity" "$app"
codesign --verify --strict "$app"
if [ "$identity" = "-" ]; then
  echo "Built $app (ad-hoc signed)"
else
  echo "Built $app (signed: $identity)"
fi
