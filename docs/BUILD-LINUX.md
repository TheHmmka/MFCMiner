# MFC Miner for Linux

The Linux preview is a tray application for Debian 12 or later. The `arm64` package runs CPU mining and suits Debian virtual machines on Apple Silicon. The `amd64` package includes CPU and NVIDIA CUDA mining. The package includes the MFCoin node and Main Net chain specification.

## Install

1. In a terminal, run `dpkg --print-architecture` to check which package you need.
2. Download the matching `.deb` and `SHA256SUMS.txt` from a successful run on the `linux` branch. [Linux builds](https://github.com/TheHmmka/MFCMiner/actions/workflows/linux-preview.yml)
3. Run `sha256sum` on the downloaded `.deb` and compare the result with its entry in `SHA256SUMS.txt`. Then install the package from its download folder.

```sh
sudo apt install ./MFC-Miner-1.10.2-linux-arm64.deb
```

Use the `amd64` filename on an x86_64 system. Open **MFC Miner** from the app menu. The hammer icon appears in a desktop tray that supports AppIndicator. On desktops without a tray, the app opens a window with the same controls. Debian GNOME users can enable the tray with the AppIndicator extension. [Debian AppIndicator for GNOME](https://packages.debian.org/bookworm/gnome-shell-extension-appindicator)

## Start mining

1. Open **Wallet** in the tray. Create a wallet and save its 12 recovery words, or connect an existing public `mfcx1…` payout address.
2. Select **CPU** or **CUDA** and choose **Start mining**. The first run synchronizes the node with Main Net before mining begins.
3. Check hashrate, balance and the session block count from the tray. Use **Open mining log** to see synchronization and mining output.

For CPU mining, choose the thread count. For CUDA mining, set a fixed load of 25%, 50%, 75% or 100% or use the day and night schedule. The default schedule uses 75% between 08:00 and 22:00 and 100% overnight, in the desktop's local time.

Settings are stored under `$XDG_CONFIG_HOME/mfc-miner` (by default `~/.config/mfc-miner`). The node database and logs are stored under `$XDG_DATA_HOME/mfc-miner` (by default `~/.local/share/mfc-miner`).

The amd64 CUDA helper has native code for GeForce RTX 20, 30, 40 and 50, with a `compute_75` PTX fallback for other compatible NVIDIA cards. CUDA execution requires a Linux system with a supported NVIDIA GPU and compatible driver. UTM on Apple Silicon is suitable for the ARM64 CPU and tray checks. [CUDA requirements](https://docs.nvidia.com/cuda/archive/13.2.1/cuda-installation-guide-linux/index.html)

## Build and verify

Build in a Debian 12 environment on the target architecture. The build uses Rust 1.93.0, a native C and C++ toolchain, LLVM/libclang, Protobuf, and the inputs recorded in the build report. To build the full amd64 package, use CUDA Toolkit 13.2 with `nvcc` and `cuobjdump` on `PATH`. The workflow specifies the build dependencies and produces a CPU-only package for arm64. [Linux workflow](../.github/workflows/linux-preview.yml)

```sh
./Scripts/build-linux.sh
```

Outputs are written to `dist/linux/`. Use `--node-only` to build the detached node for a byte-for-byte comparison. GitHub Actions builds the node twice per architecture in separate clean checkouts and Cargo directories. Compare files for the same architecture and build inputs using the recorded SHA-256 values.
