<img src="docs/icon.png" width="96" height="96" alt="">

# MFC Miner

Community MFCoin Main Net miner for the macOS menu bar, Windows notification area and Linux desktop tray. Each download includes the node and everything the app needs to run. Use Metal or CPU mining on Apple Silicon, CUDA or CPU mining on Windows x64, and CPU or NVIDIA CUDA mining on Linux.

[macOS instructions](#macos) · [Windows instructions](#windows) · [Linux preview](#linux-preview) · [Русская инструкция](docs/README.ru.md) · [All releases](https://github.com/TheHmmka/MFCMiner/releases)

## Downloads

**Main Net upgrade**

Stop mining and install the updated package before block **632,700** (expected around January 11, 2027). These builds include node **0.2.2** for ASERT difficulty adjustment. Keep your wallet and existing node data. Older nodes can follow a separate chain after activation. [Main Net notice](https://mf.life/alerts/)

### macOS on Apple Silicon

[Download MFC-Miner-1.9.4-macOS-arm64.dmg](https://github.com/TheHmmka/MFCMiner/releases/download/v1.9.4/MFC-Miner-1.9.4-macOS-arm64.dmg)

### Windows x64

[Download MFC Miner 1.10.3 for Windows](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.3-windows/MFC-Miner-1.10.3-windows-x64.zip) · [SHA256SUMS.txt](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.3-windows/SHA256SUMS.txt) · [Windows release notes](https://github.com/TheHmmka/MFCMiner/releases/tag/v1.10.3-windows)

### Linux AMD64 and ARM64

[Download Linux AMD64](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.3-linux-preview/MFC-Miner-1.10.3-linux-amd64.deb) · [Download Linux ARM64](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.3-linux-preview/MFC-Miner-1.10.3-linux-arm64.deb) · [SHA256SUMS.txt](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.3-linux-preview/SHA256SUMS.txt) · [Linux preview release](https://github.com/TheHmmka/MFCMiner/releases/tag/v1.10.3-linux-preview)

## Block counters in the source build

On macOS, Windows and Linux, **Blocks found** counts blocks mined by this device in the current session. **Blocks confirmed** counts those same blocks once the local node verifies their hashes on the finalized Main Net chain. A competing block can win, so some found blocks may never be confirmed.

Both counters reset when you start a new session. Changing GPU load or CPU thread count during mining keeps the counts. Stopping the miner freezes the displayed totals, including any blocks still awaiting confirmation. The wallet balance is separate and includes rewards from all devices using the same address.

## macOS

### macOS requirements

- Apple Silicon Mac, M1 or newer
- macOS 11 Big Sur or newer
- An internet connection for Main Net synchronization and mining

The deployment target is macOS 11. Runtime checks for this release were performed on an M4 Max with macOS 26.

### Install and start on macOS

1. Open the DMG and drag **MFC Miner** to **Applications**.
2. Launch it from Applications. The app appears as a hammer icon in the menu bar.
3. Open **Wallet** and create a wallet, or paste an existing public `mfcx1…` reward address.
4. Choose **Metal (GPU)** or **CPU**. Set GPU load from 25% to 100%, or choose the CPU thread count.
5. Start mining from the menu bar. The menu shows live hashrate, balance and blocks found in the current session.

The first time you choose **Start mining**, the bundled node syncs with Main Net. Mining begins once the node has caught up.

#### Gatekeeper on first launch

macOS may ask for confirmation because this release is not signed with a Developer ID certificate. Approve this app once for this Mac.

1. Try to open **MFC Miner** once and close the warning.
2. Open **System Settings → Privacy & Security**.
3. Scroll to the security message for **MFC Miner** and choose **Open Anyway**.
4. Confirm **Open** in the dialog.

On macOS Big Sur and Monterey, use **System Preferences → Security & Privacy → General → Open Anyway**. The approval applies to this app. [Apple’s Gatekeeper guide](https://support.apple.com/en-us/102445)

### Wallet and data on macOS

Creating a wallet generates the recovery words locally. The 12 words are shown once, so save them in a secure place before closing the window. Importing an existing wallet for rewards and balance monitoring needs only its public `mfcx1…` address. Never share recovery words or private keys.

The app stores preferences, the public payout address, the Main Net database and logs at `~/Library/Application Support/MFC Miner`. It reads the balance from the public MFCoin explorer.

### macOS controls and monitoring

- Metal GPU or CPU mining modes
- GPU load limits from 25% to 100%
- Configurable CPU thread count
- Optional day and night schedule with editable times and day load
- Live hashrate, balance and blocks found during the current session
- GPU temperature and macOS thermal state when the system exposes those sensors
- **MFCoin links** opens the official site, mining guide, Main Net explorer and source code in your browser

Schedules use the Mac’s local time. If a schedule is not enabled, the manually selected mode and load remain active.

Mining rewards are determined by the live network. Hashrate and mining time do not guarantee a reward. Running a miner uses electricity and may increase heat and fan noise.

### Build from source on macOS

Install Xcode with Swift 6, Rustup, and Protobuf's `protoc` on an Apple Silicon Mac. Run the following in the repository.

```sh
rustup toolchain install 1.93.0 --profile minimal
./Scripts/build-release.sh
```

The script builds the pinned node, verifies the bundled Python archive and writes the DMG and component checksums to `dist/`. Use the Rustup version of `cargo` or set `MFC_CARGO` to that executable. See the [reproducible build guide](docs/REPRODUCIBLE-BUILD.md) when you need to compare the bundled node byte for byte.

The release includes the unsigned node for independent comparison, a build record with exact toolchain versions and input digests, and a checksum manifest for the installed app. `SHA256SUMS.txt` verifies the downloads, including the DMG.

The bundled Astral CPython runtime retains the bytes and signatures from its verified archive. The MFC Miner executables and app bundle use an ad hoc signature.

## Windows

### Windows requirements

- Windows x64 and an internet connection for Main Net synchronization and mining.
- For CUDA mining, a compatible NVIDIA driver. The ZIP targets GeForce RTX 20, 30, 40 and 50 series GPUs and includes PTX for other compatible NVIDIA GPUs with compute capability 7.5 or later. [CUDA compatibility and build guide](docs/BUILD-WINDOWS.md)

### Install and start on Windows

Download the Windows ZIP and `SHA256SUMS.txt`. In PowerShell, run this command from the download folder and compare the result with the ZIP entry in `SHA256SUMS.txt`.

```powershell
Get-FileHash .\MFC-Miner-1.10.3-windows-x64.zip -Algorithm SHA256
```

1. Extract the entire ZIP into one folder and open `MFCMiner.exe` from that folder.
2. Right-click the hammer icon in the Windows notification area. In **Wallet**, select **Create wallet…** or **Connect wallet…** to enter an existing public `mfcx1…` address.
3. In **Device**, select **CPU** or **CUDA (NVIDIA GPU)**, then choose **Start mining**. The first session waits for the bundled node to catch up with Main Net.

`MFCMiner.exe` is unsigned. Microsoft Defender SmartScreen may show a warning on first launch. [Microsoft SmartScreen documentation](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation)

### Wallet and data on Windows

Wallet creation shows the 12 recovery words once. Save them before closing the window. An existing wallet can be connected using its public payout address.

Preferences, the public payout address, the node database and logs are stored under `%LOCALAPPDATA%\MFC Miner`. Use **Open mining log** in the notification area menu to view the session log.

### Windows controls and monitoring

- **CPU threads** sets how many CPU threads the miner uses.
- **GPU schedule** controls the daytime GPU load and start times. By default, the miner uses 75% from 08:00 to 22:00 in Windows local time and 100% overnight. Turn off the schedule to choose **Manual GPU load** from 25% to 100%.
- **Hashrate** shows sync status during startup and measured MH/s once mining begins. The balance and block counters update while the miner is running.
- **Stop mining** ends the current session. You can then change devices or connect another wallet.

### Build from source on Windows

Use x64 Developer PowerShell for Visual Studio 2022 and install the [required Windows SDK, .NET, CUDA, LLVM and Rust tools](docs/BUILD-WINDOWS.md#build-on-windows). Run these commands from the repository folder.

```powershell
rustup toolchain install 1.93.0-x86_64-pc-windows-msvc --profile minimal
.\Scripts\build-windows.ps1
```

The script writes the ZIP, detached `mfc-node.exe`, toolchain record and checksums to `dist\`. [Reproducible Windows build instructions](docs/BUILD-WINDOWS.md#check-the-build)

MFC Miner connects to the MFCoin Main Net. Read the upstream protocol and node source in the [MFCoin repository](https://github.com/PavelMuntyan/mfcoin-2).

## Linux preview

The Linux preview is a native package built for Debian 12. ARM64 supports CPU mining and suits Debian virtual machines on Apple Silicon. AMD64 supports CPU mining and includes the NVIDIA CUDA helper. The package uses Debian’s system Python. CI verifies the CUDA kernels. A physical NVIDIA device test is pending.

Download the package matching `dpkg --print-architecture`, then verify it against the release `SHA256SUMS.txt` before installing. The package and detached helper are unsigned. The application falls back to a small control window when the desktop has no AppIndicator tray.

```sh
sha256sum --ignore-missing --strict --check SHA256SUMS.txt
sudo apt install ./MFC-Miner-1.10.3-linux-arm64.deb
```

Use the `amd64` filename on x86_64. Open **MFC Miner** from the app menu, create or connect a public `mfcx1…` payout address, and start mining. Debian GNOME users can install `gnome-shell-extension-appindicator` to show the hammer icon in the top panel. [Linux installation and reproducible build guide](docs/BUILD-LINUX.md)

## License

MFC Miner is distributed under the MIT License. [License](LICENSE) · [Included software](ThirdParty/README.md)
