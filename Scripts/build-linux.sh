#!/usr/bin/env bash
set -euo pipefail

# Reproducible native Debian build for MFC Miner.  The script deliberately
# builds for the host architecture: CI runs it once on amd64 and once on arm64.

usage() {
    cat >&2 <<'EOF'
Usage: Scripts/build-linux.sh [--node-only] [--jobs N]

Builds the native Debian package in dist/linux.  amd64 packages require the
CUDA toolkit (nvcc/cuobjdump); arm64 packages are CPU-only.
EOF
}

node_only=false
jobs="${MFC_BUILD_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '2')}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --node-only) node_only=true; shift ;;
        --jobs)
            [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || { usage; exit 2; }
            jobs="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

root=$(cd "$(dirname "$0")/.." && pwd -P)
build_root="$root/.build/linux"
dist="$root/dist/linux"
mkdir -p "$build_root" "$dist"

command -v git >/dev/null || { echo 'git is required' >&2; exit 1; }
command -v cargo >/dev/null || { echo 'cargo (Rustup) is required' >&2; exit 1; }
command -v rustc >/dev/null || { echo 'rustc (Rustup) is required' >&2; exit 1; }
command -v rustup >/dev/null || { echo 'rustup is required for the pinned Rust toolchain' >&2; exit 1; }
command -v dpkg >/dev/null || { echo 'dpkg is required (Debian)' >&2; exit 1; }
command -v dpkg-deb >/dev/null || { echo 'dpkg-deb is required (Debian)' >&2; exit 1; }
command -v dpkg-query >/dev/null || { echo 'dpkg-query is required (Debian)' >&2; exit 1; }
command -v sha256sum >/dev/null || { echo 'sha256sum is required' >&2; exit 1; }
command -v curl >/dev/null || { echo 'curl is required' >&2; exit 1; }

arch=$(dpkg --print-architecture)
case "$arch" in
    amd64) target=x86_64-unknown-linux-gnu ;;
    arm64) target=aarch64-unknown-linux-gnu ;;
    *) echo "Unsupported Debian architecture: $arch (expected amd64 or arm64)" >&2; exit 1 ;;
esac
rust_version=1.93.0
rust_toolchain="$rust_version-$target"
upstream="${MFC_UPSTREAM_REPO:-https://github.com/PavelMuntyan/mfcoin-2.git}"
node_revision=e46c69103086f73fcb1441906a3e1ed4dd6e7fe7
cuda_revision=3375c2fe488b58ddf182bae7a3a461c165049d88
cuda_sha=18727d311fb548b9789dbb14af0b372f86a66d07fd12ed13836daf88aa71f1f2
node_patch="$root/ThirdParty/mfcoin-2.patch"
cuda_patch="$root/ThirdParty/mfcoin-cuda-windows.patch"
work=$(mktemp -d "$build_root/work.XXXXXX")
cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT INT TERM
source_dir="$work/node-source"
target_dir="$work/node-target"
mkdir -p "$source_dir"
git init --quiet "$source_dir"
git -C "$source_dir" config core.autocrlf false
git -C "$source_dir" fetch --no-tags --depth=1 "$upstream" "$node_revision"
git -C "$source_dir" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD
[[ "$(git -C "$source_dir" rev-parse HEAD)" == "$node_revision" ]] || { echo 'Unexpected node revision' >&2; exit 1; }
git -C "$source_dir" apply --check "$node_patch"
git -C "$source_dir" apply "$node_patch"
epoch=$(git -C "$source_dir" show -s --format=%ct HEAD)

# Every build gets a clean cargo target. CARGO_HOME may be supplied by CI as a
# cache, but it is remapped and never becomes part of the resulting binary.
cargo_home=${CARGO_HOME:-"$work/cargo-home"}
mkdir -p "$cargo_home"
export CARGO_HOME CARGO_TARGET_DIR="$target_dir" CARGO_INCREMENTAL=0
export CARGO_HOME=$(cd "$cargo_home" && pwd -P)
export SKIP_WASM_BUILD=1 SOURCE_DATE_EPOCH="$epoch" LC_ALL=C TZ=UTC
debian_snapshot=${MFC_DEBIAN_SNAPSHOT:-20261214T120000Z}
[[ "$debian_snapshot" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo 'MFC_DEBIAN_SNAPSHOT must look like YYYYMMDDTHHMMSSZ' >&2; exit 1; }
if [[ -z "${LIBCLANG_PATH:-}" ]] && command -v clang >/dev/null 2>&1; then
    export LIBCLANG_PATH="$(dirname "$(command -v clang)")/../lib"
fi
if [[ -z "${PROTOC:-}" ]]; then
    case "$arch" in
        amd64)
            protoc_archive=protoc-32.0-linux-x86_64.zip
            protoc_sha=7ca037bfe5e5cabd4255ccd21dd265f79eb82d3c010117994f5dc81d2140ee88
            ;;
        arm64)
            protoc_archive=protoc-32.0-linux-aarch_64.zip
            protoc_sha=56af3fc2e43a0230802e6fadb621d890ba506c5c17a1ae1070f685fe79ba12d0
            ;;
    esac
    curl --proto '=https' --fail --silent --show-error --location --retry 3 \
        "https://github.com/protocolbuffers/protobuf/releases/download/v32.0/$protoc_archive" \
        --output "$work/$protoc_archive"
    printf '%s  %s\n' "$protoc_sha" "$work/$protoc_archive" | sha256sum --check -
    unzip -q "$work/$protoc_archive" -d "$work/protoc"
    PROTOC="$work/protoc/bin/protoc"
fi
export PROTOC
[[ -x "$PROTOC" ]] || { echo 'PROTOC must point to an executable' >&2; exit 1; }

prefixes=("$root=/build/mfcminer" "$source_dir=/mfcoin-2" "$CARGO_HOME=/cargo" "$target_dir=/target")
rust_flags=('-Cdebuginfo=0')
native_flags=()
for prefix in "${prefixes[@]}"; do
    rust_flags+=("--remap-path-prefix=$prefix")
    native_flags+=("-ffile-prefix-map=${prefix%%=*}=${prefix#*=}")
done
export CARGO_ENCODED_RUSTFLAGS
CARGO_ENCODED_RUSTFLAGS=$(IFS=$'\x1f'; printf '%s' "${rust_flags[*]}")
export CC_SHELL_ESCAPED_FLAGS=1
target_flags_name="CFLAGS_${target//-/_}"
cxx_flags_name="CXXFLAGS_${target//-/_}"
printf -v "$target_flags_name" '%q ' "${native_flags[@]}"
printf -v "$cxx_flags_name" '%q ' "${native_flags[@]}"
export "$target_flags_name" "$cxx_flags_name"

if ! rustup toolchain list 2>/dev/null | grep -q "^${rust_toolchain//./\\.}[[:space:]]"; then
    rustup toolchain install --profile minimal "$rust_toolchain"
fi
(
    cd "$source_dir"
    cargo +"$rust_toolchain" build --locked --release --jobs "$jobs" \
        --target "$target" --package solochain-template-node --bin solochain-template-node
)
node="$work/mfc-node"
install -m 755 "$target_dir/$target/release/solochain-template-node" "$node"
if command -v strip >/dev/null; then strip --strip-debug "$node"; fi
node_version=$("$node" --version)
printf '%s\n' "$node_version"
[[ "$node_version" == *" 0.2.2-"* ]] || { echo 'Expected MFCoin node 0.2.2' >&2; exit 1; }

node_record="$work/build.txt"
{
    printf 'MFC Miner Linux build\nVersion: 1.10.3\nArchitecture: %s\nTarget: %s\n' "$arch" "$target"
    printf 'Node version: %s\n' "$node_version"
    printf 'Upstream: %s\nMFCoin node commit: %s\nCUDA source commit: %s\nSOURCE_DATE_EPOCH: %s\nDebian snapshot: %s\n' "$upstream" "$node_revision" "$cuda_revision" "$SOURCE_DATE_EPOCH" "$debian_snapshot"
    printf 'Rust toolchain: %s\n' "$rust_toolchain"
    rustc +"$rust_toolchain" --version --verbose
    cargo +"$rust_toolchain" --version
    printf 'protoc: '; "$PROTOC" --version
    printf 'gcc: '; ${CC:-cc} --version | sed -n '1p'
    if command -v g++ >/dev/null 2>&1; then printf 'g++: '; g++ --version | sed -n '1p'; fi
    if command -v clang >/dev/null 2>&1; then printf 'clang: '; clang --version | sed -n '1p'; fi
    if command -v llvm-config >/dev/null 2>&1; then printf 'libclang/LLVM: '; llvm-config --version; fi
    if command -v ld >/dev/null 2>&1; then printf 'binutils ld: '; ld --version | sed -n '1p'; fi
    if command -v openssl >/dev/null 2>&1; then printf 'OpenSSL: '; openssl version; fi
    if command -v python3 >/dev/null 2>&1; then printf 'Python: '; python3 --version; fi
    if command -v nvcc >/dev/null 2>&1; then printf 'nvcc: '; nvcc --version | tail -n 1; fi
    printf 'libc: '; ldd --version | sed -n '1p'
    printf 'dpkg: '; dpkg --version | sed -n '1p'
    printf '\nInstalled Debian package versions\n'
    dpkg-query -W -f='${db:Status-Status}\t${binary:Package}=${Version}\n' | sed -n 's/^installed\t//p' | LC_ALL=C sort
    printf '\nBuild inputs\n'
    sha256sum "$source_dir/Cargo.lock" | sed "s#  $source_dir/#  #"
    sha256sum "$node_patch" | sed "s#  $root/#  #"
    printf '%s  mining/cuda-sha256.cu (upstream)\n' "$cuda_sha"
    sha256sum "$cuda_patch" | sed "s#  $root/#  #"
    if [[ -n "${protoc_archive:-}" ]]; then printf '%s  %s\n' "$protoc_sha" "$protoc_archive"; fi
    printf '\nFlags\nRust remap prefixes: %s\nNative flags: %s\n' "${prefixes[*]}" "${native_flags[*]}"
} > "$node_record"

if [[ "$node_only" == true ]]; then
    install -m 755 "$node" "$dist/mfc-node"
    install -m 644 "$node_record" "$dist/build.txt"
    (cd "$dist" && sha256sum mfc-node build.txt > SHA256SUMS.txt)
    printf 'Node: %s\n' "$dist/mfc-node"
    exit 0
fi

stage="$work/package"
mkdir -p "$stage/DEBIAN" "$stage/usr/bin" "$stage/usr/lib/mfc-miner/Helpers" \
    "$stage/usr/lib/mfc-miner/Resources/App" "$stage/usr/lib/mfc-miner/Resources/Session" \
    "$stage/usr/lib/mfc-miner/Resources" "$stage/usr/share/applications" "$stage/usr/share/icons/hicolor/256x256/apps"
install -m 755 "$node" "$stage/usr/lib/mfc-miner/Helpers/mfc-node"
install -m 644 "$root/Resources/chain-spec.raw.json" "$stage/usr/lib/mfc-miner/Resources/"
install -m 644 "$root/Sources/Session/miner_session.py" "$stage/usr/lib/mfc-miner/Resources/Session/"
install -m 644 "$root/docs/icon.png" "$stage/usr/share/icons/hicolor/256x256/apps/mfc-miner.png"
install -m 644 "$root/LICENSE" "$stage/usr/lib/mfc-miner/Resources/LICENSE.txt"
install -m 644 "$root/ThirdParty/mfcoin-2.LICENSE" "$stage/usr/lib/mfc-miner/Resources/MFCoin-node-LICENSE.txt"
install -m 644 "$root/ThirdParty/README.md" "$stage/usr/lib/mfc-miner/Resources/THIRD-PARTY.txt"

[[ -f "$root/Sources/Linux/App/mfc_miner.py" ]] || { echo 'Sources/Linux/App/mfc_miner.py is missing' >&2; exit 1; }
install -m 644 "$root/Sources/Linux/App/mfc_miner.py" "$stage/usr/lib/mfc-miner/Resources/App/"
cat > "$stage/usr/bin/mfc-miner" <<'EOF'
#!/bin/sh
exec /usr/bin/python3 -I -B -u /usr/lib/mfc-miner/Resources/App/mfc_miner.py "$@"
EOF
chmod 755 "$stage/usr/bin/mfc-miner"
cat > "$stage/usr/share/applications/mfc-miner.desktop" <<'EOF'
[Desktop Entry]
Name=MFC Miner
Comment=Mine MFCoin with CPU or NVIDIA CUDA
Exec=/usr/bin/mfc-miner
Icon=mfc-miner
Terminal=false
Type=Application
Categories=Utility;System;
EOF

cuda_helper="$stage/usr/lib/mfc-miner/Helpers/MFCCudaMiner"
cuda_built=false
if [[ "$arch" == amd64 && -n "${NVCC:-}" ]]; then nvcc="$NVCC"; elif [[ "$arch" == amd64 ]] && command -v nvcc >/dev/null; then nvcc=$(command -v nvcc); else nvcc=; fi
if [[ "$arch" == amd64 && -n "$nvcc" ]]; then
    cuobjdump=${CUOBJDUMP:-$(command -v cuobjdump || true)}
    [[ -n "$cuobjdump" && -x "$cuobjdump" ]] || { echo 'cuobjdump is required to verify CUDA code objects' >&2; exit 1; }
    cuda_root="$work/cuda-source"
    cuda_source="$cuda_root/mining/cuda-sha256.cu"
    mkdir -p "$(dirname "$cuda_source")"
    git init --quiet "$cuda_root"
    git -C "$cuda_root" config core.autocrlf false
    curl --proto '=https' --fail --silent --show-error --location \
        "https://raw.githubusercontent.com/PavelMuntyan/mfcoin-2/$cuda_revision/mining/cuda-sha256.cu" -o "$cuda_source"
    printf '%s  %s\n' "$cuda_sha" "$cuda_source" | sha256sum -c -
    git -C "$cuda_root" apply --check "$cuda_patch"
    git -C "$cuda_root" apply "$cuda_patch"
    cuda_arches=(75 86 89 120)
    cuda_args=(-O3 -std=c++14 --cudart=static)
    for cuda_arch in "${cuda_arches[@]}"; do cuda_args+=(-gencode "arch=compute_${cuda_arch},code=sm_${cuda_arch}"); done
    cuda_args+=(-gencode arch=compute_75,code=compute_75 "$cuda_source" -o "$cuda_helper" -lcrypto)
    "$nvcc" "${cuda_args[@]}"
    chmod 755 "$cuda_helper"
    [[ ! -x "$cuda_helper" ]] && { echo 'CUDA helper was not produced' >&2; exit 1; }
    cuda_images=$("$cuobjdump" --list-elf "$cuda_helper")
    for cuda_arch in 75 86 89 120; do
        grep -Eq "sm_${cuda_arch}\.cubin" <<<"$cuda_images" || { echo "CUDA executable is missing native sm_$cuda_arch code" >&2; exit 1; }
    done
    cuda_ptx=$("$cuobjdump" --dump-ptx --gpu-architecture sm_75 "$cuda_helper")
    grep -Eq '^[[:space:]]*\.target[[:space:]]+sm_75\b' <<<"$cuda_ptx" || { echo 'CUDA executable is missing compute_75 PTX' >&2; exit 1; }
    for kernel in mineKernel validateKernel; do
        grep -Eq "\.entry[[:space:]]+[^[:space:]]*${kernel}" <<<"$cuda_ptx" || { echo "CUDA PTX is missing $kernel" >&2; exit 1; }
    done
    # Keep the vector result visible in CI logs for diagnosis.
    "$cuda_helper" --host-self-test
    cuda_built=true
    {
        printf 'CUDA: %s\n' "$nvcc"
        "$nvcc" --version
        printf 'cuobjdump: %s\n' "$cuobjdump"
        printf 'CUDA native architectures: sm_75 sm_86 sm_89 sm_120\nCUDA PTX fallback: compute_75\n'
    } >> "$node_record"
else
    printf 'CUDA: not built (CPU-only architecture or nvcc unavailable)\n' >> "$node_record"
fi
if [[ "$arch" == amd64 && "$cuda_built" != true && "${MFC_ALLOW_CPU_ONLY_AMD64:-0}" != 1 ]]; then
    echo 'nvcc is required for an amd64 package (set MFC_ALLOW_CPU_ONLY_AMD64=1 only for a CPU-only development build)' >&2
    exit 1
fi

cp "$node_record" "$stage/usr/lib/mfc-miner/Resources/build.txt"
control_arch=$arch
depends='libc6, libgcc-s1, libstdc++6, python3 (>= 3.11), python3-gi, gir1.2-gtk-3.0, gir1.2-ayatanaappindicator3-0.1 | gir1.2-appindicator3-0.1 | gir1.2-appindicator3-0, curl, xdg-utils, libssl3 | libssl3t64'
cat > "$stage/DEBIAN/control" <<EOF
Package: mfc-miner
Version: 1.10.3
Section: utils
Priority: optional
Architecture: $control_arch
Depends: $depends
Maintainer: MFC Miner contributors
Suggests: gnome-shell-extension-appindicator
Description: MFCoin CPU and NVIDIA CUDA miner
 A native Debian tray application for mining MFCoin.
EOF
# dpkg-deb honors SOURCE_DATE_EPOCH, but normalize every staged input as well
# so copies from a checkout cannot leak filesystem mtimes into the archive.
find "$stage" -exec touch -d "@$SOURCE_DATE_EPOCH" {} +
dpkg-deb --build --root-owner-group "$stage" "$dist/MFC-Miner-1.10.3-linux-$arch.deb" >/dev/null
install -m 755 "$node" "$dist/mfc-node"
install -m 644 "$node_record" "$dist/build.txt"
components="$dist/components.txt"
(
    cd "$stage"
    find usr -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' file; do
        sha256sum "$file"
    done
) > "$components"
if [[ "$cuda_built" == true ]]; then
    install -m 755 "$cuda_helper" "$dist/MFCCudaMiner"
fi
(
    cd "$dist"
    rm -f SHA256SUMS.txt
    files=("MFC-Miner-1.10.3-linux-$arch.deb" mfc-node build.txt components.txt)
    if [[ "$cuda_built" == true ]]; then files+=(MFCCudaMiner); fi
    sha256sum "${files[@]}" > SHA256SUMS.txt
)
printf 'Package: %s\nCUDA included: %s\nComponents: %s\nSHA256SUMS: %s\n' "$dist/MFC-Miner-1.10.3-linux-$arch.deb" "$cuda_built" "$components" "$dist/SHA256SUMS.txt"
