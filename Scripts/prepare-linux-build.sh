#!/usr/bin/env bash
set -euo pipefail

# Prepare a Debian 12 build host. Run this inside the pinned Debian container
# used by CI, or on an equivalent Debian 12 installation before build-linux.sh.

usage() {
    cat >&2 <<'EOF'
Usage: Scripts/prepare-linux-build.sh [--node-only]

Installs the pinned Rust toolchain and Debian build dependencies. On amd64,
the full build also installs the CUDA 13.2 compiler and inspection tools.
EOF
}

node_only=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --node-only) node_only=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

[[ "$EUID" -eq 0 ]] || { echo 'Run this preparation script as root on Debian.' >&2; exit 1; }
command -v dpkg >/dev/null || { echo 'dpkg is required (Debian).' >&2; exit 1; }

arch=$(dpkg --print-architecture)
case "$arch" in
    amd64) rust_target=x86_64-unknown-linux-gnu ;;
    arm64) rust_target=aarch64-unknown-linux-gnu ;;
    *) echo "Unsupported Debian architecture: $arch (expected amd64 or arm64)." >&2; exit 1 ;;
esac

snapshot=${MFC_DEBIAN_SNAPSHOT:-20261214T120000Z}
[[ "$snapshot" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || {
    echo 'MFC_DEBIAN_SNAPSHOT must look like YYYYMMDDTHHMMSSZ.' >&2
    exit 2
}
work=$(mktemp -d /tmp/mfc-linux-prepare.XXXXXX)
apt_sources="$work/debian.list"
cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT INT TERM
export DEBIAN_FRONTEND=noninteractive
apt_options=(
    -o "Dir::Etc::sourcelist=$apt_sources"
    -o 'Dir::Etc::sourceparts=-'
    -o 'Acquire::Retries=3'
)
write_sources() {
    local scheme=$1
    cat > "$apt_sources" <<EOF
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg check-valid-until=no] ${scheme}://snapshot.debian.org/archive/debian/${snapshot}/ bookworm main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg check-valid-until=no] ${scheme}://snapshot.debian.org/archive/debian/${snapshot}/ bookworm-updates main
deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg check-valid-until=no] ${scheme}://snapshot.debian.org/archive/debian-security/${snapshot}/ bookworm-security main
EOF
}
apt_update() { apt-get "${apt_options[@]}" update; }
apt_install() { apt-get "${apt_options[@]}" install -y --no-install-recommends "$@"; }

# The slim image may need a CA bundle before it can reach the HTTPS snapshot.
if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    write_sources http
    apt_update
    apt_install ca-certificates
fi
write_sources https
apt_update
apt_install \
    ca-certificates curl unzip xz-utils git build-essential cmake pkg-config \
    libssl-dev libclang-dev python3 python3-gi gir1.2-gtk-3.0 \
    gir1.2-ayatanaappindicator3-0.1 xvfb xauth dbus-x11 file binutils dpkg-dev xdg-utils

if [[ "$arch" == amd64 && "$node_only" != true ]]; then
    cuda_keyring="$work/cuda-keyring.deb"
    curl --proto '=https' --fail --location --retry 3 \
        https://developer.download.nvidia.com/compute/cuda/repos/debian12/x86_64/cuda-keyring_1.1-1_all.deb \
        --output "$cuda_keyring"
    printf '%s  %s\n' e7f219eab6fe4819cdb5c15b98233dc3420302d9c00883219cd3d896857cf48d "$cuda_keyring" | sha256sum --check -
    dpkg --install "$cuda_keyring"
    cat >> "$apt_sources" <<EOF
deb [signed-by=/usr/share/keyrings/cuda-archive-keyring.gpg] https://developer.download.nvidia.com/compute/cuda/repos/debian12/x86_64/ /
EOF
    apt_update
    apt_install \
        cuda-nvcc-13-2=13.2.78-1 cuda-cudart-dev-13-2=13.2.75-1 \
        cuda-crt-13-2=13.2.78-1 cuda-cuobjdump-13-2=13.2.78-1 \
        libnvvm-13-2=13.2.78-1 libnvptxcompiler-13-2=13.2.78-1 \
        cuda-culibos-dev-13-2=13.2.75-1 cuda-driver-dev-13-2=13.2.75-1 \
        cuda-cudart-13-2=13.2.75-1 cuda-cccl-13-2=13.2.75-1
    test "$(/usr/local/cuda-13.2/bin/nvcc --version | sed -n 's/.*V\([0-9.]*\).*/\1/p' | tail -1)" = 13.2.78
    test -x /usr/local/cuda-13.2/bin/cuobjdump
fi

rust_toolchain="1.93.0-$rust_target"
if ! command -v rustup >/dev/null; then
    curl --proto '=https' --tlsv1.2 --fail --location --retry 3 \
        https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none
    export PATH="$HOME/.cargo/bin:$PATH"
fi
rustup toolchain install --profile minimal "$rust_toolchain"
rustup run "$rust_toolchain" rustc --version --verbose

printf 'Prepared Debian %s for %s (%s build)\n' "$arch" "$rust_target" "$([[ "$node_only" == true ]] && printf node-only || printf full)"
