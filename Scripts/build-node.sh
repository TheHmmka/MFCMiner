#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
build_dir="$root/.build"
revision=e46c69103086f73fcb1441906a3e1ed4dd6e7fe7
upstream=https://github.com/PavelMuntyan/mfcoin-2.git
rust_version=1.93.0
target=aarch64-apple-darwin
if [[ $(uname -m) != arm64 ]]; then
    printf 'Run this node build on an Apple Silicon Mac.\n' >&2
    exit 1
fi

cargo_command=$(command -v "${MFC_CARGO:-cargo}")
rustc_command="$(dirname "$cargo_command")/rustc"
export RUSTUP_TOOLCHAIN="$rust_version-$target"
export RUSTC="$rustc_command"
cargo_version=$("$cargo_command" +"$rust_version" --version --verbose)
rustc_version=$("$rustc_command" +"$rust_version" --version --verbose)

mkdir -p "${CARGO_HOME:-$HOME/.cargo}"
export CARGO_HOME
CARGO_HOME=$(cd "${CARGO_HOME:-$HOME/.cargo}" && pwd -P)
export CARGO_INCREMENTAL=0 LC_ALL=C TZ=UTC
export SDKROOT
SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export MACOSX_DEPLOYMENT_TARGET=11.0
export CC_aarch64_apple_darwin CXX_aarch64_apple_darwin
CC_aarch64_apple_darwin=$(xcrun --find clang)
CXX_aarch64_apple_darwin=$(xcrun --find clang++)
clang_dir=$(dirname "$CC_aarch64_apple_darwin")
export LIBCLANG_PATH
LIBCLANG_PATH=$(cd "$clang_dir/../lib" && pwd -P)
# bindgen links the Xcode library by its @rpath install name.
export DYLD_FALLBACK_LIBRARY_PATH="$LIBCLANG_PATH"
export PROTOC="${PROTOC:-$(command -v protoc)}"
protoc_version=$("$PROTOC" --version)

mkdir -p "$build_dir"
source_dir=$(mktemp -d "$build_dir/node-source.XXXXXX")
trap 'rm -rf -- "$source_dir"' EXIT

git -C "$source_dir" init --quiet
git -C "$source_dir" fetch --no-tags --depth=1 "${MFC_UPSTREAM_REPO:-$upstream}" "$revision"
git -C "$source_dir" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD
test "$(git -C "$source_dir" rev-parse HEAD)" = "$revision"
git -C "$source_dir" apply --check "$root/ThirdParty/mfcoin-2.patch"
git -C "$source_dir" apply "$root/ThirdParty/mfcoin-2.patch"

export CARGO_TARGET_DIR="$build_dir/node-target"
export SOURCE_DATE_EPOCH
SOURCE_DATE_EPOCH=$(git -C "$source_dir" show -s --format=%ct HEAD)

# The bundled raw Main Net chain spec already contains the genesis runtime.
export SKIP_WASM_BUILD=1

# rustc uses the last matching prefix. Put the specific directories last.
prefixes=(
    "$build_dir=/build/mfcminer"
    "$source_dir=/mfcoin-2"
    "$CARGO_HOME=/cargo"
)
rust_flags=()
for prefix in "${prefixes[@]}"; do
    rust_flags+=("--remap-path-prefix=$prefix")
done
export CARGO_ENCODED_RUSTFLAGS
CARGO_ENCODED_RUSTFLAGS=$(IFS=$'\x1f'; printf '%s' "${rust_flags[*]}")
export CC_SHELL_ESCAPED_FLAGS=1 CFLAGS_aarch64_apple_darwin CXXFLAGS_aarch64_apple_darwin
CFLAGS_aarch64_apple_darwin=$(printf -- '-ffile-prefix-map=%q ' "${prefixes[@]}")
CXXFLAGS_aarch64_apple_darwin=$CFLAGS_aarch64_apple_darwin

(
    cd "$source_dir"
    # Strip debug records during linking so they cannot affect the Mach-O UUID.
    "$cargo_command" +"$rust_version" rustc --locked --release --jobs "${MFC_BUILD_JOBS:-8}" \
        --target "$target" --package solochain-template-node --bin solochain-template-node \
        -- -C link-arg=-Wl,-reproducible,-S
)
/usr/bin/install -m 755 "$CARGO_TARGET_DIR/$target/release/solochain-template-node" "$source_dir/mfc-node"
/usr/bin/codesign --force --sign - --timestamp=none "$source_dir/mfc-node"
/usr/bin/codesign --verify --strict "$source_dir/mfc-node"
node_version=$("$source_dir/mfc-node" --version)
printf '%s\n' "$node_version"
[[ "$node_version" == *" 0.2.2-"* ]] || { echo 'Expected MFCoin node 0.2.2' >&2; exit 1; }

# Normalize using the same operation verifiers can run on a copy from the DMG.
/usr/bin/install -m 644 "$source_dir/mfc-node" "$source_dir/mfc-node.unsigned"
/usr/bin/codesign --remove-signature "$source_dir/mfc-node.unsigned"

(
    cd "$source_dir"
    printf 'Upstream: %s\nUpstream commit: %s\nTarget: %s (macOS %s)\nSOURCE_DATE_EPOCH: %s\n' \
        "$upstream" "$revision" "$target" "$MACOSX_DEPLOYMENT_TARGET" "$SOURCE_DATE_EPOCH"
    printf 'Node version: %s\n' "$node_version"
    printf 'Final link: -Wl,-reproducible,-S\n'
    printf '\nSource inputs\n'
    /usr/bin/shasum -a 256 Cargo.lock
    /usr/bin/shasum -a 256 "$root/ThirdParty/mfcoin-2.patch" | awk '{ print $1 "  ThirdParty/mfcoin-2.patch" }'
    printf '\nToolchain\n'
    xcodebuild -version
    printf 'macOS SDK %s (build %s)\n' "$(xcrun --sdk macosx --show-sdk-version)" \
        "$(xcrun --sdk macosx --show-sdk-build-version)"
    "$CC_aarch64_apple_darwin" --version | sed -n '1p'
    xcrun ld -version_details | awk -F '"' '$2 == "version" { print "Apple ld " $4; exit }'
    printf 'libclang from the selected Xcode toolchain\n%s\n%s\n%s\n' \
        "$protoc_version" "$rustc_version" "$cargo_version"
    printf '\nSHA-256 of node files\n'
    /usr/bin/shasum -a 256 mfc-node mfc-node.unsigned
) > "$source_dir/mfc-node-build.txt"
mv "$source_dir/mfc-node" "$source_dir/mfc-node.unsigned" "$source_dir/mfc-node-build.txt" "$build_dir/"
