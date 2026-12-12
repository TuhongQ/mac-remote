#!/bin/bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
default_output="$source_dir/../build/ios"
mkdir -p "${1:-$default_output}"
output="$(cd "${1:-$default_output}" && pwd)"
staging="$(mktemp -d "$output/.package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

app="$staging/Payload/MacRemote.app"
mkdir -p "$app" "$output/module-cache"

sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
compiler_flags=()
if [[ "${SWIFT_PLUGIN_SANDBOX:-1}" == 0 ]]; then
  compiler_flags+=(-Xfrontend -disable-sandbox)
fi
xcrun --sdk iphoneos swiftc -O -swift-version 5 -parse-as-library "${compiler_flags[@]}" \
  -sdk "$sdk" -target arm64-apple-ios16.1 -module-cache-path "$output/module-cache" \
  -module-name MacRemote "$source_dir"/Sources/*.swift -o "$app/MacRemote"

cp "$source_dir/Info.plist" "$app/"
/usr/bin/plutil -lint "$app/Info.plist"
printf 'APPL????' > "$app/PkgInfo"
xcrun --sdk macosx swift -module-cache-path "$output/module-cache" "$source_dir/make-icon.swift" "$app/AppIcon60@3x.png"
/usr/bin/sips -z 120 120 "$app/AppIcon60@3x.png" --out "$app/AppIcon60@2x.png" >/dev/null
/usr/bin/sips -z 152 152 "$app/AppIcon60@3x.png" --out "$app/AppIcon76@2x.png" >/dev/null
/usr/bin/sips -z 167 167 "$app/AppIcon60@3x.png" --out "$app/AppIconPadPro@2x.png" >/dev/null
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"

(
  cd "$staging"
  /usr/bin/zip -qry MacRemote-iOS16.1.ipa Payload
)
mv -f "$staging/MacRemote-iOS16.1.ipa" "$output/MacRemote-iOS16.1.ipa"
printf '%s\n' "$output/MacRemote-iOS16.1.ipa"
