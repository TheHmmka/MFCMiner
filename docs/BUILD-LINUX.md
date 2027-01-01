# MFC Miner for Linux

The Linux preview is a native tray application for Debian 12 or later. The ARM64 package runs CPU mining and suits Debian virtual machines on Apple Silicon. The AMD64 package runs CPU mining and includes NVIDIA CUDA code for GeForce RTX 20, 30, 40 and 50 series, plus `compute_75` PTX for compatible cards. UTM on Apple Silicon has no NVIDIA passthrough, so it can validate the ARM64 CPU package and the GTK/AppIndicator interface only.

## Install the preview

Download the package matching `dpkg --print-architecture` from the [Linux preview release](https://github.com/TheHmmka/MFCMiner/releases/tag/v1.10.4-linux-preview). The release also includes a detached node, the AMD64 CUDA helper, build records, component manifests, reproducibility reports and one `SHA256SUMS.txt` covering every release file.

```sh
sha256sum --ignore-missing --strict --check SHA256SUMS.txt
sudo apt install ./MFC-Miner-1.10.4-linux-arm64.deb
```

Use the `amd64` filename on an x86_64 system. The package is unsigned. It uses Debian’s system Python and does not download Python packages at runtime. Start **MFC Miner** from the app menu, create a wallet or connect an existing public `mfcx1…` payout address, and choose **Start mining**. The first run synchronizes the node with Main Net before mining begins.

GNOME users can install `gnome-shell-extension-appindicator` and enable it in the Extensions app to show the hammer icon in the top panel. The application opens a fallback GTK control window when the desktop has no AppIndicator support. The default GPU schedule uses 75% from 08:00 to 22:00 and 100% overnight, in local time.

## Verify the package payload

The release includes `components-linux-amd64.txt` and `components-linux-arm64.txt`. Each line contains a SHA-256 and a path relative to the extracted package root. Verify the package archive first, then compare the installed payload.

```sh
arch=$(dpkg --print-architecture)
download_dir=$PWD
package_root=$(mktemp -d)
dpkg-deb --extract "MFC-Miner-1.10.4-linux-${arch}.deb" "$package_root"
(cd "$package_root" && sha256sum --strict --check "$download_dir/components-linux-${arch}.txt")
cmp "$package_root/usr/lib/mfc-miner/Helpers/mfc-node" "mfc-node-linux-${arch}"
```

The detached node and CUDA helper can be checked directly from `SHA256SUMS.txt`. A physical NVIDIA GPU has not been used for the preview’s runtime check. The CI verifies CUDA code objects and the host SHA-256 self-test.

## Reproduce the Debian build

Build on the target architecture in the pinned Debian 12 Bookworm container used by CI. The image digest is `sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e`. Preparation uses the signed Debian and Debian Security snapshot dated `20261214T120000Z`, so package versions remain fixed; the complete package-version list is recorded in `build.txt`.

```sh
mkdir -p "$PWD/linux-build-output"
git archive --format=tar v1.10.4-linux-preview | docker run --rm -i --platform linux/arm64 \
  --volume "$PWD/linux-build-output:/out" \
  debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e \
  /bin/bash -lc 'mkdir /src && tar -xf - -C /src && cd /src && ./Scripts/prepare-linux-build.sh && export PATH="$HOME/.cargo/bin:/usr/local/cuda-13.2/bin:$PATH" LIBCLANG_PATH=/usr/lib/llvm-14/lib && CARGO_HOME=/tmp/mfc-cargo ./Scripts/build-linux.sh && cp -a dist/linux/. /out/'
```

Run the command from a Git checkout with the release tag available. Choose `linux/amd64` for the AMD64 package. The container uses the exact source tag and writes its outputs to `linux-build-output/` on the host. The preparation script installs Rust 1.93.0 and adds CUDA Toolkit 13.2.1 for a full AMD64 build. Pass `--node-only` to both scripts to rebuild just the detached node.

```sh
./Scripts/prepare-linux-build.sh --node-only
export PATH="$HOME/.cargo/bin:$PATH" LIBCLANG_PATH=/usr/lib/llvm-14/lib
CARGO_HOME="$(mktemp -d)" ./Scripts/build-linux.sh --node-only --jobs 4
```

Compare the rebuilt node with the detached release file for the same architecture. For example, with the ARM64 release node in your current folder:

```sh
sha256sum linux-build-output/mfc-node mfc-node-linux-arm64
cmp linux-build-output/mfc-node mfc-node-linux-arm64
```

The build record lists the Rust, Cargo, Protobuf, compiler, libc, dpkg and CUDA versions, installed Debian package versions, hashes of build inputs and remapped source paths. CI builds each architecture in two clean checkouts with separate Cargo directories and compares the node bytes.

## CI and release artifacts

The [Linux workflow](../.github/workflows/linux-preview.yml) runs on pushes to `linux` and `main`, pull requests to `main`, and manual dispatch. It builds both packages, checks the installed files and wallet creation, starts GTK in an offscreen session, verifies the CUDA kernels and compares the detached nodes. On pushes to `linux` or `main`, it also assembles the `MFC-Miner-Linux-Release` artifact for publication.

Release assets use these names so that ARM64 and AMD64 files cannot be confused:

- `MFC-Miner-1.10.4-linux-amd64.deb` and `MFC-Miner-1.10.4-linux-arm64.deb`
- `mfc-node-linux-amd64` and `mfc-node-linux-arm64`
- `MFCCudaMiner-linux-amd64`
- `build-linux-amd64.txt` and `build-linux-arm64.txt`
- `components-linux-amd64.txt` and `components-linux-arm64.txt`
- `mfc-node-reproducibility-linux-amd64.txt` and `mfc-node-reproducibility-linux-arm64.txt`
- `SHA256SUMS.txt`
