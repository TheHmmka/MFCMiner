"""Check GPU invocation, mining measurements, and block confirmation tracking."""

import io
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch


FOUND = "MFC_BLOCK_FOUND height=42 hash=0x" + "11" * 32
FOUND_OTHER = "MFC_BLOCK_FOUND height=43 hash=0x" + "22" * 32
FOUND_WRONG = "MFC_BLOCK_FOUND height=42 hash=0x" + "33" * 32
LEGACY_BLOCK = "Successfully mined block on top of: local block"


def emitter(*lines):
    return [sys.executable, "-I", "-B", "-u", "-c", f"print({chr(10).join(lines)!r})"]


def confirmation_rpc(finalized_height, block_hashes, calls, *, unavailable=False):
    """Return a small local-RPC double for SessionOutput.update_confirmations."""

    final_hash = "0x" + "aa" * 32

    def rpc(_port, method, params=None):
        calls.append((method, params or []))
        if unavailable:
            raise OSError("temporary RPC outage")
        if method == "chain_getFinalizedHead":
            return final_hash
        if method == "chain_getHeader":
            assert params == [final_hash]
            return {"number": hex(finalized_height)}
        if method == "chain_getBlockHash":
            assert len(params) == 1
            return block_hashes.get(params[0])
        raise AssertionError(f"unexpected RPC method {method}")

    return rpc


def assert_blocks(output, expected_found, expected_confirmed, rate):
    found, confirmed, measured = output.stats(75, 0)
    assert found == expected_found
    assert confirmed == expected_confirmed
    assert measured == rate


def check(session_path, directory):
    session = runpy.run_path(str(session_path))
    backend = session["GPU_BACKEND"].upper()
    uses_cuda = os.name == "nt" or sys.platform.startswith("linux")
    assert backend == ("CUDA" if uses_cuda else "METAL")
    assert session["GPU_OPTION"] == ("--cuda" if uses_cuda else "--metal")
    assert ("--opencl" in session["GPU_BACKENDS"]) == (os.name == "nt")
    gpu_helper = directory / "gpu-helper"
    gate = directory / "state" / "menu-ready-test"
    run_gpu = session["run_gpu"]
    with patch.dict(run_gpu.__globals__, {"run_worker": lambda command, cwd, output, **kwargs: (command, cwd, kwargs)}):
        command, cwd, flags = run_gpu(gpu_helper, 53123, gate, None)
    if uses_cuda:
        assert command == [str(gpu_helper), "--rpc", "http://127.0.0.1:53123", "--gate", gate.name]
        assert cwd == gate.parent
    else:
        assert command == [str(gpu_helper), "53123", str(gate)]
        assert cwd == session["CONTENTS"]
    assert flags == {"gpu": True}

    # Windows OpenCL uses the same localhost RPC and relative gate protocol as
    # CUDA. Exercise it on every host by isolating the platform globals.
    opencl_helper = directory / "opencl-helper.exe"
    with patch.dict(run_gpu.__globals__, {
        "WINDOWS": True,
        "LINUX": False,
        "run_worker": lambda command, cwd, output, **kwargs: (command, cwd, kwargs),
    }):
        command, cwd, flags = run_gpu(opencl_helper, 53123, gate, None)
    assert command == [str(opencl_helper), "--rpc", "http://127.0.0.1:53123", "--gate", gate.name]
    assert cwd == gate.parent
    assert flags == {"gpu": True}

    rate = f"MFC_{backend}_HASHRATE load=75 hps=1234567890"
    other_rate = f"MFC_{backend}_HASHRATE load=75 hps=9876543210"
    legacy = directory / "legacy.log"
    if os.name == "nt":
        with legacy.open("a", encoding="utf-8") as node, legacy.open("a", encoding="utf-8") as gpu:
            subprocess.run(emitter(rate), stdout=gpu, check=True, timeout=10)
            subprocess.run(emitter(LEGACY_BLOCK, other_rate), stdout=node, check=True, timeout=10)
        if rate not in legacy.read_text(encoding="utf-8"):
            print("Reproduced the previous Windows log overwrite.")

    log = directory / "session.log"
    with log.open("w", encoding="utf-8", buffering=1) as stream:
        output = session["SessionOutput"](stream, use_gpu=True)
        started = time.monotonic()
        with session["run_worker"](emitter(rate), directory, output, gpu=True) as gpu:
            assert gpu.wait(timeout=10) == 0
        with session["run_worker"](emitter(FOUND, LEGACY_BLOCK, FOUND, other_rate), directory, output) as node:
            assert node.wait(timeout=10) == 0

        # Only structured node imports count. A stale sample or a different
        # load setting must not affect either counter.
        assert output.stats(75, started) == (1, 0, 1234567890)
        assert output.stats(50, started) == (1, 0, None)
        assert output.stats(75, time.monotonic()) == (1, 0, None)
        output.collect(io.StringIO(FOUND_OTHER + "\nMFC_METAL_SEAL accepted=true\n"), gpu=True)
        output.collect(io.StringIO("MFC_BLOCK_FOUND height=43 hash=0xdeadbeef\n"), gpu=False)
        assert_blocks(output, 1, 0, 1234567890)

        calls = []
        rpc = confirmation_rpc(41, {42: "0x" + "33" * 32}, calls)
        with patch.dict(output.update_confirmations.__globals__, {"rpc": rpc}):
            output.update_confirmations(53123)
        assert_blocks(output, 1, 0, 1234567890)
        assert [method for method, _ in calls] == [
            "chain_getFinalizedHead", "chain_getHeader"
        ]

        # Two competing local blocks at height 42. Only the canonical one counts.
        output.collect(io.StringIO(FOUND_WRONG + "\n"), gpu=False)
        assert_blocks(output, 2, 0, 1234567890)
        calls.clear()
        rpc = confirmation_rpc(42, {42: "0x" + "11" * 32}, calls)
        with patch.dict(output.update_confirmations.__globals__, {"rpc": rpc}):
            output.update_confirmations(53123)
        assert_blocks(output, 2, 1, 1234567890)
        assert ("chain_getBlockHash", [42]) in calls

        calls.clear()
        output.collect(io.StringIO(FOUND + "\n"), gpu=False)
        with patch.dict(output.update_confirmations.__globals__, {"rpc": rpc}):
            output.update_confirmations(53123)
        assert not calls
        assert_blocks(output, 2, 1, 1234567890)
    assert log.read_text(encoding="utf-8").splitlines() == [
        rate, FOUND, LEGACY_BLOCK, FOUND, other_rate, FOUND_OTHER, "MFC_METAL_SEAL accepted=true",
        "MFC_BLOCK_FOUND height=43 hash=0xdeadbeef", FOUND_WRONG,
        FOUND.replace("_FOUND ", "_CONFIRMED "), FOUND_WRONG.replace("_FOUND ", "_ORPHANED "), FOUND
    ]

    # Exercise CPU parsing too, including a different valid height and a
    # temporary RPC failure. The failure must be retryable on the next call.
    cpu_log = directory / "cpu-session.log"
    with cpu_log.open("w", encoding="utf-8", buffering=1) as stream:
        cpu = session["SessionOutput"](stream, use_gpu=False)
        cpu.collect(
            io.StringIO(FOUND_OTHER + "\n" + FOUND_OTHER + "\n" + LEGACY_BLOCK + "\n"),
            gpu=False,
        )
        assert_blocks(cpu, 1, 0, None)
        calls = []
        outage = confirmation_rpc(43, {43: "0x" + "99" * 32}, calls, unavailable=True)
        with patch.dict(cpu.update_confirmations.__globals__, {"rpc": outage}):
            cpu.update_confirmations(53123)
        assert_blocks(cpu, 1, 0, None)

        calls.clear()
        rpc = confirmation_rpc(43, {43: None}, calls)
        with patch.dict(cpu.update_confirmations.__globals__, {"rpc": rpc}):
            cpu.update_confirmations(53123)
        assert_blocks(cpu, 1, 0, None)
        rpc = confirmation_rpc(43, {43: "0x" + "22" * 32}, calls)
        with patch.dict(cpu.update_confirmations.__globals__, {"rpc": rpc}):
            cpu.update_confirmations(53123)
        assert_blocks(cpu, 1, 1, None)

    assert cpu_log.read_text(encoding="utf-8").splitlines() == [
        FOUND_OTHER, FOUND_OTHER, LEGACY_BLOCK, FOUND_OTHER.replace("_FOUND ", "_CONFIRMED ")
    ]
    print(f"{backend} hashrate and CPU/GPU block confirmation tracking passed.")

    # Rates are selected by the active backend. A CUDA sample must not make an
    # OpenCL session appear alive, and CPU samples remain independent.
    opencl_rate = "MFC_OPENCL_HASHRATE load=75 hps=2468"
    cuda_rate = "MFC_CUDA_HASHRATE load=75 hps=1357"
    with log.open("w", encoding="utf-8", buffering=1) as stream:
        opencl_output = session["SessionOutput"](stream, use_gpu=True, gpu_backend="OpenCL")
        started = time.monotonic()
        with session["run_worker"](emitter(cuda_rate), directory, opencl_output, gpu=True) as worker:
            assert worker.wait(timeout=10) == 0
        assert opencl_output.stats(75, started) == (0, 0, None)
        started = time.monotonic()
        with session["run_worker"](emitter(opencl_rate), directory, opencl_output, gpu=True) as worker:
            assert worker.wait(timeout=10) == 0
        assert opencl_output.stats(75, started) == (0, 0, 2468)
        opencl_output.collect(io.StringIO(FOUND + "\n"), gpu=False)
        assert_blocks(opencl_output, 1, 0, 2468)
        rpc = confirmation_rpc(42, {42: "0x" + "11" * 32}, [])
        with patch.dict(opencl_output.update_confirmations.__globals__, {"rpc": rpc}):
            opencl_output.update_confirmations(53123)
        assert_blocks(opencl_output, 1, 1, 2468)

    cpu_rate = "MFC_HASHRATE threads=2 hps=8642"
    with log.open("w", encoding="utf-8", buffering=1) as stream:
        cpu_output = session["SessionOutput"](stream, use_gpu=False)
        started = time.monotonic()
        with session["run_worker"](emitter(cpu_rate), directory, cpu_output) as worker:
            assert worker.wait(timeout=10) == 0
        assert cpu_output.stats(2, started) == (0, 0, 8642)
    print(f"{backend}, Windows OpenCL and CPU session output verified.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mfc-output-test-") as directory:
        check(Path(sys.argv[1]), Path(directory))
