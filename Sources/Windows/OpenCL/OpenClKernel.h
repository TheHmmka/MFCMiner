#pragma once

namespace mfc::opencl_detail {

// Port of the upstream MFCoin SHA-256 nonce search in cuda-sha256.cu.
// The message is the 32-byte pre-hash followed by the nonce in little endian.
inline constexpr char kernelSource[] = R"CLC(
__constant uint SHA256_K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
};

inline uint rotate_right(uint value, uint bits) {
    return rotate(value, 32u - bits);
}

inline uint swap_bytes(uint value) {
    return (value << 24) | ((value & 0x0000ff00u) << 8) | ((value >> 8) & 0x0000ff00u) | (value >> 24);
}

inline void hash_nonce(__global const uint* pre_hash, ulong nonce, uint* digest) {
    uint words[16];
    for (uint index = 0; index < 8; ++index) words[index] = pre_hash[index];
    words[8] = swap_bytes((uint)nonce);
    words[9] = swap_bytes((uint)(nonce >> 32));
    words[10] = 0x80000000u;
    for (uint index = 11; index < 15; ++index) words[index] = 0;
    words[15] = 320;

    uint a = 0x6a09e667u;
    uint b = 0xbb67ae85u;
    uint c = 0x3c6ef372u;
    uint d = 0xa54ff53au;
    uint e = 0x510e527fu;
    uint f = 0x9b05688cu;
    uint g = 0x1f83d9abu;
    uint h = 0x5be0cd19u;
    for (uint round = 0; round < 64; ++round) {
        const uint slot = round & 15u;
        if (round >= 16) {
            const uint x = words[(round - 15) & 15u];
            const uint y = words[(round - 2) & 15u];
            const uint sigma0 = rotate_right(x, 7) ^ rotate_right(x, 18) ^ (x >> 3);
            const uint sigma1 = rotate_right(y, 17) ^ rotate_right(y, 19) ^ (y >> 10);
            words[slot] += sigma0 + words[(round - 7) & 15u] + sigma1;
        }
        const uint sum1 = rotate_right(e, 6) ^ rotate_right(e, 11) ^ rotate_right(e, 25);
        const uint choice = (e & f) ^ (~e & g);
        const uint first = h + sum1 + choice + SHA256_K[round] + words[slot];
        const uint sum0 = rotate_right(a, 2) ^ rotate_right(a, 13) ^ rotate_right(a, 22);
        const uint majority = (a & b) ^ (a & c) ^ (b & c);
        h = g;
        g = f;
        f = e;
        e = d + first;
        d = c;
        c = b;
        b = a;
        a = first + sum0 + majority;
    }
    digest[0] = a + 0x6a09e667u;
    digest[1] = b + 0xbb67ae85u;
    digest[2] = c + 0x3c6ef372u;
    digest[3] = d + 0xa54ff53au;
    digest[4] = e + 0x510e527fu;
    digest[5] = f + 0x9b05688cu;
    digest[6] = g + 0x1f83d9abu;
    digest[7] = h + 0x5be0cd19u;
}

inline bool meets_target(const uint* digest, __global const uint* target) {
    for (uint word = 0; word < 8; ++word) {
        if (digest[word] < target[word]) return true;
        if (digest[word] > target[word]) return false;
    }
    return true;
}

__kernel void digest_kernel(__global const uint* pre_hash, __global const ulong* nonces,
                            __global uint* output, uint count) {
    const uint index = get_global_id(0);
    if (index >= count) return;
    uint digest[8];
    hash_nonce(pre_hash, nonces[index], digest);
    for (uint word = 0; word < 8; ++word) output[index * 8 + word] = digest[word];
}

__kernel void mine_kernel(__global const uint* pre_hash, __global const uint* target,
                          ulong base, uint count, volatile __global uint* found) {
    const uint offset = get_global_id(0);
    if (offset >= count) return;
    uint digest[8];
    hash_nonce(pre_hash, base + (ulong)offset, digest);
    // The host stores a 32-bit offset so every 64-bit nonce remains valid.
    if (meets_target(digest, target)) atomic_min(found, offset);
}
)CLC";

} // namespace mfc::opencl_detail
