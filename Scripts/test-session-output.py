"""Check GPU invocation and that child output preserves mining measurements."""

import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch


BLOCK = "Successfully mined block on top of: local block"


def emitter(*lines):
    return [sys.executable, "-I", "-B", "-u", "-c", f"print({chr(10).join(lines)!r})"]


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
            subprocess.run(emitter(BLOCK, other_rate), stdout=node, check=True, timeout=10)
        if rate not in legacy.read_text(encoding="utf-8"):
            print("Reproduced the previous Windows log overwrite.")

    log = directory / "session.log"
    with log.open("w", encoding="utf-8", buffering=1) as stream:
        output = session["SessionOutput"](stream, use_gpu=True)
        started = time.monotonic()
        with session["run_worker"](emitter(rate), directory, output, gpu=True) as gpu:
            assert gpu.wait(timeout=10) == 0
        with session["run_worker"](emitter(BLOCK, other_rate), directory, output) as node:
            assert node.wait(timeout=10) == 0
        assert output.stats(75, started) == (1, 1234567890)
        assert output.stats(50, started) == (1, None)
        assert output.stats(75, time.monotonic()) == (1, None)
    assert log.read_text(encoding="utf-8").splitlines() == [rate, BLOCK, other_rate]

    # Rates are selected by the active backend. A CUDA sample must not make an
    # OpenCL session appear alive, and CPU samples remain independent.
    opencl_rate = "MFC_OPENCL_HASHRATE load=75 hps=2468"
    cuda_rate = "MFC_CUDA_HASHRATE load=75 hps=1357"
    with log.open("w", encoding="utf-8", buffering=1) as stream:
        opencl_output = session["SessionOutput"](stream, use_gpu=True, gpu_backend="OpenCL")
        started = time.monotonic()
        with session["run_worker"](emitter(cuda_rate), directory, opencl_output, gpu=True) as worker:
            assert worker.wait(timeout=10) == 0
        assert opencl_output.stats(75, started) == (0, None)
        started = time.monotonic()
        with session["run_worker"](emitter(opencl_rate), directory, opencl_output, gpu=True) as worker:
            assert worker.wait(timeout=10) == 0
        assert opencl_output.stats(75, started) == (0, 2468)

    cpu_rate = "MFC_HASHRATE threads=2 hps=8642"
    with log.open("w", encoding="utf-8", buffering=1) as stream:
        cpu_output = session["SessionOutput"](stream, use_gpu=False)
        started = time.monotonic()
        with session["run_worker"](emitter(cpu_rate), directory, cpu_output) as worker:
            assert worker.wait(timeout=10) == 0
        assert cpu_output.stats(2, started) == (0, 8642)
    print(f"{backend}, Windows OpenCL and CPU session output verified.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="mfc-output-test-") as directory:
        check(Path(sys.argv[1]), Path(directory))
