# Reproduce the MFCoin node in MFC Miner

The comparison target is the **stripped, unsigned `mfc-node`**. The build saves it as `.build/mfc-node.unsigned`. The release provides the same bytes as `MFC-Miner-1.9.5-mfc-node-unsigned`. You can also obtain those bytes from the DMG by removing the code signature from a copy of the bundled node.

## v1.9.5 build inputs

Use the matching tag for each release. Version 1.9.5 adds an event for locally mined blocks. The patch also declares `sp-consensus` as a direct node dependency in the manifest and lockfile using the existing locked version. The node hash differs from v1.9.4.

The build fetches MFCoin commit `e46c69103086f73fcb1441906a3e1ed4dd6e7fe7`, applies [the MFC Miner patch](../ThirdParty/mfcoin-2.patch), and builds with the patched `Cargo.lock` using `--locked`. The target is `aarch64-apple-darwin` with a macOS 11.0 deployment target.

| Tool | Version |
| --- | --- |
| Xcode | 27.3 (27C47) |
| macOS SDK | 27.3 (26C57) |
| Apple Clang and libclang | Xcode 27.3, Clang 21.0.0 (`clang-2100.5.3.3`) |
| Apple linker | 27200 |
| Rust | 1.93.0 (`254b59607`, LLVM 21.1.8) |
| Cargo | 1.93.0 (`083ac5135`) |
| Protobuf compiler | `libprotoc 32.0` |

The reference builds ran on Apple Silicon with macOS 26.7.4 (25G429). The release's `MFC-Miner-1.9.5-mfc-node-build.txt` records full Rust and Cargo versions, the input checksums, and both signed and unsigned node hashes.

## Build and compare

Install the reference Xcode, Rustup and `protoc`. Select that Xcode before building. If you have multiple Xcode installations, set `DEVELOPER_DIR` to the selected installation's `Contents/Developer` directory. Put Rustup's `cargo` on your `PATH` or set `MFC_CARGO` to the absolute path of that shim. Set `PROTOC` to its absolute path if needed.

```sh
git clone --branch v1.9.5 https://github.com/TheHmmka/MFCMiner.git
cd MFCMiner
rustup toolchain install 1.93.0-aarch64-apple-darwin --profile minimal
./Scripts/build-node.sh
shasum -a 256 .build/mfc-node.unsigned
```

By default Cargo uses `$HOME/.cargo`. For an isolated cache, create one with `mkdir -p .build/cargo-home` and set `export CARGO_HOME="$(cd .build/cargo-home && pwd -P)"` before building. The script canonicalizes `CARGO_HOME` and remaps build paths for Rust and native dependencies. [Rust source path remapping](https://doc.rust-lang.org/rustc/remap-source-paths.html)

Use the script for the reference build flags. It uses `cargo rustc --locked --release` with incremental compilation disabled and passes `-reproducible -S` to the linker. It skips recompiling the runtime WASM because the packaged raw Main Net chain specification already contains the genesis runtime.

Download the unsigned asset from the [v1.9.5 release](https://github.com/TheHmmka/MFCMiner/releases/tag/v1.9.5). Compare its SHA-256 with the value you built, or compare the files directly.

```sh
cmp .build/mfc-node.unsigned ~/Downloads/MFC-Miner-1.9.5-mfc-node-unsigned
```

To check the node **inside the DMG**, open the image and run the following from the clone. Adjust the volume path if macOS mounted it under a different name.

```sh
cp "/Volumes/MFC Miner/MFC Miner.app/Contents/Helpers/mfc-node" .build/mfc-node-from-dmg
/usr/bin/codesign --remove-signature .build/mfc-node-from-dmg
cmp .build/mfc-node.unsigned .build/mfc-node-from-dmg
```

## Verify the downloads and the app

From the folder with all release assets, run `shasum -a 256 -c SHA256SUMS.txt`. This checks the DMG, unsigned node, build record and component manifest. The DMG hash verifies that exact download. Filesystem metadata can vary when a new DMG is created.

To check the app's files, save the component manifest outside the mounted image. With the release files in `~/Downloads`, run the following.

```sh
cd "/Volumes/MFC Miner/MFC Miner.app"
shasum -a 256 -c ~/Downloads/MFC-Miner-1.9.5-components.txt
codesign --verify --deep --strict .
```

The component manifest uses paths relative to `MFC Miner.app` and lists symlink destinations in comments. `./Scripts/build-release.sh` builds the node, packages and verifies the app, and writes these assets to `dist/`. Use `--reuse-node` to package a verified node from the same directory's `.build/`.

## Python and code signatures

MFC Miner bundles the arm64 install-only stripped CPython 3.13.18 archive from Astral's `20261208` release. The package checks the archive's SHA-256 and compares every bundled Python file and symlink directly with the archive after app signing. Python retains the original contents and code signatures. [Astral Python Build Standalone](https://github.com/astral-sh/python-build-standalone/releases/tag/20261208)

The linker strips the node's debug records, and the build signs the node with `codesign --force --sign - --timestamp=none` for macOS launch. The unsigned comparison file is a copy of that signed node processed with `codesign --remove-signature`. The Swift app, Metal helper, Swift compatibility library and outer app bundle also use ad hoc signatures.
