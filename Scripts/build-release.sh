#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
build="$root/.build"
dist="$root/dist"
sources="$root/Sources"
app_only=false
case "${1:-}" in
    "") ;;
    --app-only) app_only=true ;;
    *) printf 'Usage: %s [--app-only]\n' "$0" >&2; exit 2 ;;
esac
if [[ $(uname -m) != arm64 ]]; then
    printf 'Run this release build on an Apple Silicon Mac.\n' >&2
    exit 1
fi

mkdir -p "$build" "$dist"
stage=$(mktemp -d "$build/package.XXXXXX")
bundle="$stage/Install/MFC Miner.app"
contents="$bundle/Contents"
resources="$contents/Resources"
helpers="$contents/Helpers"

python_archive="$build/cpython-3.13.18-arm64.tar.gz"
python_url=https://github.com/astral-sh/python-build-standalone/releases/download/20261208/cpython-3.13.18%2B20261208-aarch64-apple-darwin-install_only_stripped.tar.gz
python_sha=84822e190b61355cb221ae0f376a29e386f0017e908876914c6bc0a15886b45a
if [[ ! -f "$python_archive" ]]; then
    /usr/bin/curl --proto '=https' --fail --silent --show-error --location --retry 2 \
        "$python_url" -o "$stage/python-download.tar.gz"
    printf '%s  %s\n' "$python_sha" "$stage/python-download.tar.gz" | /usr/bin/shasum -a 256 -c
    mv "$stage/python-download.tar.gz" "$python_archive"
fi
printf '%s  %s\n' "$python_sha" "$python_archive" | /usr/bin/shasum -a 256 -c

if [[ ! -x "$build/mfc-node" ]]; then
    /bin/bash "$root/Scripts/build-node.sh"
fi
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$helpers" "$resources/Session" "$stage/runtime" "$build/swift-cache"
cp "$sources/App/Info.plist" "$contents/Info.plist"
cp "$root/Resources/chain-spec.raw.json" "$resources/"
cp "$sources/Session/"*.py "$resources/Session/"
cp "$root/LICENSE" "$resources/LICENSE.txt"
cp "$root/ThirdParty/mfcoin-2.LICENSE" "$resources/MFCoin-node-LICENSE.txt"
cp "$root/ThirdParty/README.md" "$resources/THIRD-PARTY.txt"
if [[ -d "$sources/App/Localizations" ]]; then
    /usr/bin/ditto "$sources/App/Localizations" "$resources"
fi
tar -xzf "$python_archive" -C "$stage/runtime"
mv "$stage/runtime/python" "$resources/Python"
/usr/bin/install -m 755 "$build/mfc-node" "$helpers/mfc-node"

target=arm64-apple-macos11.0
swift_options=(-swift-version 6 -parse-as-library -O -target "$target"
    -module-cache-path "$build/swift-cache" -file-prefix-map "$root=/mfcminer")
app_rpath=(-Xlinker -rpath -Xlinker @executable_path/../Frameworks)
toolchain=$(dirname "$(dirname "$(xcrun --find swiftc)")")
concurrency="$toolchain/lib/swift-5.5/macosx/libswift_Concurrency.dylib"
if [[ $(xcrun lipo -archs "$concurrency") == arm64 ]]; then
    cp "$concurrency" "$contents/Frameworks/"
else
    xcrun lipo "$concurrency" -thin arm64 -output "$contents/Frameworks/libswift_Concurrency.dylib"
fi
xcrun clang -std=c11 -O2 -Wall -Wextra -Werror -Wunguarded-availability -target "$target" \
    "-ffile-prefix-map=$root=/mfcminer" -c "$sources/App/GPUTemperature.c" -o "$stage/GPUTemperature.o"
xcrun swiftc "${swift_options[@]}" "${app_rpath[@]}" -import-objc-header "$sources/App/GPUTemperature.h" \
    "$sources/App/"*.swift "$stage/GPUTemperature.o" -framework IOKit -o "$contents/MacOS/MFCMiner"
xcrun swiftc "${swift_options[@]}" "${app_rpath[@]}" "$sources/Metal/MetalMiner.swift" -o "$helpers/MFCMetalMiner"
xcrun swiftc "${swift_options[@]}" "$root/Scripts/make-icon.swift" -o "$stage/make-icon"
"$stage/make-icon" "$stage/AppIcon.iconset"
/usr/bin/iconutil -c icns "$stage/AppIcon.iconset" -o "$resources/AppIcon.icns"

"$resources/Python/bin/python3" -I -B "$root/Scripts/check-bundle.py" "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
printf 'Application: %s\n' "$bundle"
if "$app_only"; then
    exit 0
fi

version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$contents/Info.plist")
name="MFC-Miner-$version-macOS-arm64.dmg"
ln -s /Applications "$stage/Install/Applications"
/usr/bin/hdiutil create -quiet -volname "MFC Miner" -fs HFS+ -format UDZO \
    -srcfolder "$stage/Install" "$stage/$name"
/usr/bin/hdiutil verify -quiet "$stage/$name"
mv "$stage/$name" "$dist/$name"
(
    cd "$dist"
    /usr/bin/shasum -a 256 "$name" > SHA256SUMS.txt
    /usr/bin/shasum -a 256 -c SHA256SUMS.txt
)
printf 'Disk image: %s\n' "$dist/$name"
