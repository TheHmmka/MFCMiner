#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
build_dir="$root/.build"
revision=fe62999030d7a2316e1bbd1b63d524fa2955ba4e
upstream=https://github.com/PavelMuntyan/mfcoin-2.git
cargo_command=${MFC_CARGO:-cargo}
mkdir -p "$build_dir"
source_dir=$(mktemp -d "$build_dir/node-source.XXXXXX")

git -C "$source_dir" init --quiet
git -C "$source_dir" fetch --no-tags --depth=1 "${MFC_UPSTREAM_REPO:-$upstream}" "$revision"
git -C "$source_dir" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD
test "$(git -C "$source_dir" rev-parse HEAD)" = "$revision"
git -C "$source_dir" apply --check "$root/ThirdParty/mfcoin-2.patch"
git -C "$source_dir" apply "$root/ThirdParty/mfcoin-2.patch"

clang_dir=$(dirname "$(xcrun --find clang)")
export LIBCLANG_PATH="${LIBCLANG_PATH:-$clang_dir/../lib}"
export PROTOC="${PROTOC:-$(command -v protoc)}"
export MACOSX_DEPLOYMENT_TARGET=11.0
export CARGO_TARGET_DIR="$build_dir/node-target"

# The bundled raw Main Net chain spec already contains the genesis runtime.
export SKIP_WASM_BUILD=1

# Preserve reproducibility and omit build-machine paths from compiled diagnostics.
remap=(
    "--remap-path-prefix=$source_dir=/mfccoin-2"
    "--remap-path-prefix=$build_dir=/build/mfcminer"
    "--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo"
    "--remap-path-prefix=$HOME=/home/build"
)
export CARGO_ENCODED_RUSTFLAGS
CARGO_ENCODED_RUSTFLAGS=$(IFS=$'\x1f'; printf '%s' "${remap[*]}")

(
    cd "$source_dir"
    "$cargo_command" +1.93.0 build --locked --release --jobs "${MFC_BUILD_JOBS:-8}" \
        --target aarch64-apple-darwin --package solochain-template-node
)
/usr/bin/install -m 755 "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/solochain-template-node" "$build_dir/mfc-node"
xcrun strip -S "$build_dir/mfc-node"
/usr/bin/codesign --force --sign - "$build_dir/mfc-node"
"$build_dir/mfc-node" --version
