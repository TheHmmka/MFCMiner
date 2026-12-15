"""Check the packaged OpenCL kernel against SHA-256 on a CPU OpenCL device."""

import hashlib
from pathlib import Path
import struct
import sys

import numpy as np
import pyopencl as cl


NONCE_MASK = (1 << 64) - 1
NOT_FOUND = (1 << 32) - 1


def words(value):
    return np.frombuffer(value, dtype=">u4").astype(np.uint32)


def reference(pre_hash, nonce):
    return hashlib.sha256(pre_hash + struct.pack("<Q", nonce & NONCE_MASK)).digest()


def check(program, queue):
    context = queue.context
    memory = cl.mem_flags
    digest_kernel = cl.Kernel(program, "digest_kernel")
    mine_kernel = cl.Kernel(program, "mine_kernel")

    def input_buffer(values):
        return cl.Buffer(context, memory.READ_ONLY | memory.COPY_HOST_PTR, hostbuf=values)

    pre_hash = bytes(range(32))
    pre_hash_buffer = input_buffer(words(pre_hash))
    nonces = np.array([0, 1, 255, 256, 2**32 - 1, 2**32, 0x123456789ABCDEF, NONCE_MASK], dtype=np.uint64)
    actual = np.empty((len(nonces), 8), dtype=np.uint32)
    digests = cl.Buffer(context, memory.WRITE_ONLY, actual.nbytes)
    digest_kernel(queue, (len(nonces),), None, pre_hash_buffer, input_buffer(nonces), digests,
                  np.uint32(len(nonces)))
    cl.enqueue_copy(queue, actual, digests).wait()
    expected = np.stack([words(reference(pre_hash, int(nonce))) for nonce in nonces])
    np.testing.assert_array_equal(actual, expected)

    count = 257
    for base in (0x123456789ABCDEF0, NONCE_MASK - 3):
        hashes = [int.from_bytes(reference(pre_hash, base + offset), "big") for offset in range(count)]
        smallest = min(hashes)
        targets = (0, smallest - 1, smallest, smallest + 1, hashes[41], (1 << 256) - 1)
        for target in targets:
            actual_offset = np.array([NOT_FOUND], dtype=np.uint32)
            result = cl.Buffer(context, memory.READ_WRITE | memory.COPY_HOST_PTR, hostbuf=actual_offset)
            target_buffer = input_buffer(words(target.to_bytes(32, "big")))
            mine_kernel(queue, (264,), None, pre_hash_buffer, target_buffer, np.uint64(base), np.uint32(count), result)
            cl.enqueue_copy(queue, actual_offset, result).wait()
            expected_offset = next((index for index, digest in enumerate(hashes) if digest <= target), NOT_FOUND)
            assert actual_offset[0] == expected_offset, (base, target, int(actual_offset[0]), expected_offset)

    print(f"OpenCL SHA-256 vectors, target boundaries and nonce wrap verified on {queue.device.name}.")


if __name__ == "__main__":
    header = Path(sys.argv[1]).read_text(encoding="utf-8")
    source = header.split('R"CLC(', 1)[1].split(')CLC"', 1)[0]
    candidates = [device for platform in cl.get_platforms() for device in platform.get_devices()
                  if device.type & cl.device_type.CPU]
    if not candidates:
        raise SystemExit("A CPU OpenCL device is required for this test.")
    context = cl.Context([candidates[0]])
    check(cl.Program(context, source).build(options=["-cl-std=CL1.2"]), cl.CommandQueue(context))
