"""Validate, sign, and record the contents of the release bundle."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile


MACHO_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}
TARGET = (11, 0, 0)
ALLOWED_LIBRARIES = ("/System/Library/", "/usr/lib/", "@rpath/", "@loader_path/", "@executable_path/")


def command(*args):
    return subprocess.check_output(args, text=True)


def version_number(text):
    return (*map(int, text.split(".")), 0, 0)[:3]


def inspect_macho(path):
    arches = command("xcrun", "lipo", "-archs", str(path)).split()
    if arches != ["arm64"]:
        raise ValueError(f"{path.name}: expected arm64, got {arches}")
    version = command("xcrun", "vtool", "-show-build", str(path))
    minimum = re.search(r"^\s*minos\s+([\d.]+)\s*$", version, re.M)
    if not minimum:
        minimum = re.search(r"cmd LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version ([\d.]+)", version)
    if not minimum or version_number(minimum[1]) > TARGET:
        raise ValueError(f"{path.name}: cannot run on macOS 11.0")
    commands = command("xcrun", "otool", "-l", str(path))
    load_command = r"cmd LC_(?:LOAD(?:_WEAK|_UPWARD)?|REEXPORT|LAZY_LOAD)_DYLIB\s+cmdsize \d+\s+name (.+) \(offset \d+\)"
    for name in re.findall(load_command, commands):
        if not name.startswith(ALLOWED_LIBRARIES):
            raise ValueError(f"{path.name}: non-portable library {name}")
    for read_path in re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+) \(offset \d+\)", commands):
        if not read_path.startswith(ALLOWED_LIBRARIES):
            raise ValueError(f"{path.name}: non-portable rpath {read_path}")


def packaged_code(bundle):
    for directory, subdirectories, files in os.walk(bundle):
        for name in subdirectories + files:
            path = Path(directory) / name
            if path.is_symlink():
                target = Path(os.path.normpath(path.parent / os.readlink(path)))
                if not target.is_relative_to(bundle):
                    raise ValueError(f"{path.relative_to(bundle)}: link points outside the app")
        for name in files:
            path = Path(directory) / name
            if not path.is_symlink():
                with path.open("rb") as file:
                    if file.read(4) in MACHO_MAGIC:
                        yield path


def sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def verify_python_copy(root, archive):
    """Compare packaged files directly with the verified Astral archive."""
    actual = {p.relative_to(root) for p in root.rglob("*") if p.is_symlink() or not p.is_dir()}
    expected = set()
    with tarfile.open(archive, "r|gz") as source:
        for member in source:
            if member.isdir():
                continue
            relative = Path(member.name).relative_to("python")
            expected.add(relative)
            path = root / relative
            if member.issym() and path.is_symlink() and os.readlink(path) == member.linkname:
                continue
            if member.isfile() and path.is_file() and not path.is_symlink():
                with source.extractfile(member) as file:
                    digest = hashlib.file_digest(file, "sha256").hexdigest()
                if sha256(path) == digest:
                    continue
            raise ValueError(f"Bundled Python entry differs from the archive: {relative}")
    if not expected or actual != expected:
        raise ValueError("Bundled Python files and symlinks differ from the archive")


def write_manifest(bundle, output):
    with output.open("w", encoding="utf-8") as file:
        file.write("# SHA-256 of regular files relative to MFC Miner.app\n")
        for path in sorted(bundle.rglob("*")):
            relative = path.relative_to(bundle)
            if path.is_symlink():
                file.write(f"# Symlink {relative} -> {os.readlink(path)}\n")
            elif path.is_file():
                file.write(f"{sha256(path)}  {relative}\n")


def check_wallet(bundle):
    resources = bundle / "Contents" / "Resources"
    python = resources / "Python" / "bin" / "python3"
    script = resources / "Session" / "miner_session.py"
    with tempfile.TemporaryDirectory(prefix="wallet-check-", dir=bundle.parent.parent) as data:
        command = [str(python), "-I", "-B", "-u", str(script), data]
        created = json.loads(subprocess.check_output([*command, "--create-wallet"], timeout=15))
        address = created.get("address", "")
        phrase = created.get("recoveryPhrase", "")
        if created.get("state") != "wallet" or not address.startswith("mfcx1") or len(phrase.split()) != 12:
            raise RuntimeError("The bundled node could not generate a wallet")
        linked = json.loads(subprocess.check_output([*command, "--check-wallet", address], timeout=15))
        if linked != {"state": "wallet", "address": address} or any(Path(data).iterdir()):
            raise RuntimeError("The bundle could not link the address without storing private data")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--python-archive", type=Path, required=True)
    parser.add_argument("--manifest-output", type=Path, required=True)
    args = parser.parse_args()
    bundle = args.bundle.resolve(strict=True)
    files = sorted(packaged_code(bundle))
    python_root = bundle / "Contents" / "Resources" / "Python"
    node = bundle / "Contents" / "Helpers" / "mfc-node"
    for path in files:
        inspect_macho(path)
    signature = ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none"]
    for path in files:
        if path == node or path.is_relative_to(python_root):
            continue
        subprocess.run([*signature, str(path)], capture_output=True, check=True)
    subprocess.run([*signature, str(bundle)], check=True)
    check_wallet(bundle)
    verify_python_copy(python_root, args.python_archive)
    write_manifest(bundle, args.manifest_output)
    print(f"Checked {len(files)} arm64 binaries and libraries for macOS 11.0")


if __name__ == "__main__":
    main()
