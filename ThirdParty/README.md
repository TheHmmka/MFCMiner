# Included software

## MFCoin node

The app includes the MFCoin 2.0 node version 0.2.2 from
[PavelMuntyan/mfcoin-2](https://github.com/PavelMuntyan/mfcoin-2/tree/e46c69103086f73fcb1441906a3e1ed4dd6e7fe7)
under the [upstream license](mfcoin-2.LICENSE). The release builds this revision
with [the miner patch](mfcoin-2.patch), which adds CPU controls, hashrate logging
and a local event for each block imported with `BlockOrigin::Own`. The app uses
the event's height and hash to check finality over loopback RPC. The patch lists
`sp-consensus` as a direct node dependency using the version already locked
upstream. It does not change consensus rules or add RPC methods.
The Main Net chain spec comes from the [official endpoint](https://mf.life/api/mainnet/chain-spec)
with the additional public bootnodes from the [official mining guide](https://mf.life/mining/).

## Windows AMD OpenCL helper

The Windows preview includes an OpenCL-only helper for native AMD Radeon
solo-mining. Its OpenCL C kernels and host loop are derived from the same
pinned MFCoin CUDA mining source used by the existing CUDA helper (Unlicense);
the Windows OpenCL adaptation is recorded in
[mfcoin-opencl-windows.patch](mfcoin-opencl-windows.patch). It uses the same
node/RPC protocol and has no pool dependency. The build records the source
and patch SHA-256 values alongside the binary checksum.

Build-time headers come from [Khronos OpenCL-Headers](https://github.com/KhronosGroup/OpenCL-Headers)
at revision `4ea6df132107e3b4b9407f903204b5522fdffcd6` (2024.10.24), under its
upstream license. The runtime OpenCL implementation is not redistributed:
Windows users provide it through their AMD Radeon driver. The helper loads
`OpenCL.dll` at runtime and requires an OpenCL 1.2-capable 64-bit driver.

## CPython runtime

The bundled runtime is
[CPython 3.13.18 from Python Build Standalone](https://github.com/astral-sh/python-build-standalone/releases/tag/20261208),
maintained by Astral. Its Python Software Foundation license and third-party
notices ship with the original runtime files in the app.

The app also includes the Swift Concurrency back-deployment library supplied
by Xcode for macOS 11. [Swift source and license](https://github.com/swiftlang/swift)
