<img src="docs/icon.png" width="96" height="96" alt="">

# MFC Miner

Community MFCoin Main Net miner for the macOS menu bar and Windows notification area. Each download includes the node and everything the app needs to run. Use Metal or CPU mining on Apple Silicon, and CUDA or CPU mining on Windows x64.

[Русская инструкция](docs/README.ru.md) · [Download releases](https://github.com/TheHmmka/MFCMiner/releases)

## Downloads

### macOS on Apple Silicon

[Download MFC-Miner-1.9.3-macOS-arm64.dmg](https://github.com/TheHmmka/MFCMiner/releases/download/v1.9.3/MFC-Miner-1.9.3-macOS-arm64.dmg)

### Windows x64

[Download MFC Miner 1.10.2 for Windows](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.2-windows/MFC-Miner-1.10.2-windows-x64.zip) · [SHA256SUMS.txt](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.2-windows/SHA256SUMS.txt) · [Windows installation and build guide](docs/BUILD-WINDOWS.md)

The Windows app supports CPU mining and CUDA mining on GeForce RTX 20, 30, 40 and 50 series GPUs. Verify the ZIP against `SHA256SUMS.txt`, extract the entire archive and open `MFCMiner.exe`. The executable is unsigned, so Microsoft Defender SmartScreen may show a warning.

## macOS requirements

- Apple Silicon Mac, M1 or newer
- macOS 11 Big Sur or newer
- An internet connection for Main Net synchronization and mining

The deployment target is macOS 11. Runtime checks for this release were performed on an M4 Max with macOS 26.

## Install and start on macOS

1. Open the DMG and drag **MFC Miner** to **Applications**.
2. Launch it from Applications. The app appears as a hammer icon in the menu bar.
3. Open **Wallet** and create a wallet, or paste an existing public `mfcx1…` reward address.
4. Choose **Metal (GPU)** or **CPU**. Set GPU load from 25% to 100%, or choose the CPU thread count.
5. Start mining from the menu bar. The menu shows live hashrate, balance and blocks found in the current session.

The first time you choose **Start mining**, the bundled node syncs with Main Net. Mining begins once the node has caught up.

### Gatekeeper on first launch

macOS may ask for confirmation because this release is not signed with a Developer ID certificate. Approve this app once for this Mac.

1. Try to open **MFC Miner** once and close the warning.
2. Open **System Settings → Privacy & Security**.
3. Scroll to the security message for **MFC Miner** and choose **Open Anyway**.
4. Confirm **Open** in the dialog.

On macOS Big Sur and Monterey, use **System Preferences → Security & Privacy → General → Open Anyway**. The approval applies to this app. [Apple’s Gatekeeper guide](https://support.apple.com/en-us/102445)

## Wallet and data on macOS

Creating a wallet generates the recovery words locally. The 12 words are shown once, so save them in a secure place before closing the window. Importing an existing wallet for rewards and balance monitoring needs only its public `mfcx1…` address. Never share recovery words or private keys.

The app stores preferences, the public payout address, the Main Net database and logs at `~/Library/Application Support/MFC Miner`. It reads the balance from the public MFCoin explorer.

## macOS controls and monitoring

- Metal GPU or CPU mining modes
- GPU load limits from 25% to 100%
- Configurable CPU thread count
- Optional day and night schedule with editable times and day load
- Live hashrate, balance and blocks found during the current session
- GPU temperature and macOS thermal state when the system exposes those sensors
- **MFCoin links** opens the official site, mining guide, Main Net explorer and source code in your browser

Schedules use the Mac’s local time. If a schedule is not enabled, the manually selected mode and load remain active.

Mining rewards are determined by the live network. Hashrate and mining time do not guarantee a reward. Running a miner uses electricity and may increase heat and fan noise.

## Build from source on macOS

Install Xcode with Swift 6, Rustup, and Protobuf's `protoc` on an Apple Silicon Mac. Run the following in the repository.

```sh
rustup toolchain install 1.93.0 --profile minimal
./Scripts/build-release.sh
```

The script builds the pinned node, verifies the bundled Python archive and writes the DMG and component checksums to `dist/`. Use the Rustup version of `cargo` or set `MFC_CARGO` to that executable. See the [reproducible build guide](docs/REPRODUCIBLE-BUILD.md) when you need to compare the bundled node byte for byte.

The release includes the unsigned node for independent comparison, a build record with exact toolchain versions and input digests, and a checksum manifest for the installed app. `SHA256SUMS.txt` verifies the downloads, including the DMG.

The bundled Astral CPython runtime retains the bytes and signatures from its verified archive. The MFC Miner executables and app bundle use an ad hoc signature.

MFC Miner connects to the MFCoin Main Net. Read the upstream protocol and node source in the [MFCoin repository](https://github.com/PavelMuntyan/mfcoin-2).

## License

MFC Miner is distributed under the MIT License. [License](LICENSE) · [Included software](ThirdParty/README.md)
