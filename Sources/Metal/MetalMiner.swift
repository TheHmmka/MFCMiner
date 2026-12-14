import CryptoKit
import Darwin
import Foundation
import Metal

private let roundConstants: [UInt32] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]
private let initialState: [UInt32] = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
]

/// Rounds 0...7 only read the 32-byte pre-hash, so the host computes them once per batch.
private func midstate(_ header: ArraySlice<UInt32>) -> [UInt32] {
    var s = initialState
    for (round, word) in header.enumerated() {
        let (a, b, c, e, f, g, h) = (s[0], s[1], s[2], s[4], s[5], s[6], s[7])
        let big1 = (e >> 6 | e << 26) ^ (e >> 11 | e << 21) ^ (e >> 25 | e << 7)
        let t1 = h &+ big1 &+ ((e & f) ^ (~e & g)) &+ roundConstants[round] &+ word
        let big0 = (a >> 2 | a << 30) ^ (a >> 13 | a << 19) ^ (a >> 22 | a << 10)
        let t2 = big0 &+ ((a & b) ^ (a & c) ^ (b & c))
        s = [t1 &+ t2, a, b, c, s[3] &+ t1, e, f, g]
    }
    return s
}

/// Rounds 8...63 written out on scalar registers. With a `w[16]` array and a loop the Metal
/// compiler keeps the message schedule in thread memory, which halves the hashrate.
/// Each round renames a...h instead of shifting them; after 56 rounds the names line up again.
private let unrolledRounds: String = (8..<64).map { round in
    let names = (0..<8).map { String(UnicodeScalar(UInt8(97 + (($0 + 8 - round % 8) % 8)))) }
    var lines = ""
    if round >= 16 {
        lines += "    w\(round & 15) += s0(w\((round - 15) & 15)) + w\((round - 7) & 15) + s1(w\((round - 2) & 15));\n"
    }
    let constant = String(roundConstants[round], radix: 16)
    lines += "    R(\(names.joined(separator: ", ")), 0x\(constant)u, w\(round & 15));"
    return lines
}.joined(separator: "\n")

private let shader = #"""
#include <metal_stdlib>
using namespace metal;

inline uint rotr(uint value, uint bits) { return rotate(value, 32u - bits); }
inline uint reverseBytes(uint value) {
    return ((value & 0x000000ffu) << 24) | ((value & 0x0000ff00u) << 8)
         | ((value & 0x00ff0000u) >> 8) | ((value & 0xff000000u) >> 24);
}
inline uint S0(uint x) { return rotr(x, 2u) ^ rotr(x, 13u) ^ rotr(x, 22u); }
inline uint S1(uint x) { return rotr(x, 6u) ^ rotr(x, 11u) ^ rotr(x, 25u); }
inline uint s0(uint x) { return rotr(x, 7u) ^ rotr(x, 18u) ^ (x >> 3u); }
inline uint s1(uint x) { return rotr(x, 17u) ^ rotr(x, 19u) ^ (x >> 10u); }

// Ch(e,f,g) = g ^ (e & (f ^ g)), Maj(a,b,c) = (a & b) | (c & (a | b))
#define R(a, b, c, d, e, f, g, h, k, w) {                               \
        const uint t1 = h + S1(e) + (g ^ (e & (f ^ g))) + (k) + (w);    \
        d += t1;                                                        \
        h = t1 + S0(a) + ((a & b) | (c & (a | b)));                     \
    }

// work: [0...7] pre-hash words, [8...15] target words, [16] nonce low, [17] nonce high,
// [18] thread count, [19...26] SHA-256 state after rounds 0...7 of the pre-hash.
kernel void scanWork(constant uint *work [[buffer(0)]],
                     device atomic_uint *firstMatch [[buffer(1)]],
                     device uint *sampleDigests [[buffer(2)]],
                     uint gid [[thread_position_in_grid]]) {
    uint lo = work[16] + gid;
    uint hi = work[17] + uint(lo < work[16]);
    uint w0 = work[0], w1 = work[1], w2 = work[2], w3 = work[3];
    uint w4 = work[4], w5 = work[5], w6 = work[6], w7 = work[7];
    uint w8 = reverseBytes(lo), w9 = reverseBytes(hi);
    uint w10 = 0x80000000u, w11 = 0u, w12 = 0u, w13 = 0u, w14 = 0u, w15 = 320u;
    uint a = work[19], b = work[20], c = work[21], d = work[22];
    uint e = work[23], f = work[24], g = work[25], h = work[26];

@ROUNDS@

    bool sample = gid == 0u || gid == work[18]-1u;
    // Nearly every hash fails on the first word.
    if (!sample && a + 0x6a09e667u > work[8]) return;
    uint digest[8] = {
        a+0x6a09e667u, b+0xbb67ae85u, c+0x3c6ef372u, d+0xa54ff53au,
        e+0x510e527fu, f+0x9b05688cu, g+0x1f83d9abu, h+0x5be0cd19u,
    };
    if (sample) {
        uint sampleOffset = gid == 0u ? 0u : 8u;
        for (uint j = 0; j < 8; ++j) sampleDigests[sampleOffset+j] = digest[j];
    }
    for (uint j = 0; j < 8; ++j) {
        if (digest[j] > work[8+j]) return;
        if (digest[j] < work[8+j]) break;
    }
    atomic_fetch_min_explicit(firstMatch, gid, memory_order_relaxed);
}
"""#.replacingOccurrences(of: "@ROUNDS@", with: unrolledRounds)

private struct MinerFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct PowWork: Decodable, Equatable {
    let bestHash: String
    let preHash: String
    let target: String
}

private func decodeHash(_ hex: String) throws -> [UInt8] {
    guard hex.hasPrefix("0x"), hex.utf8.count == 66 else {
        throw MinerFailure(message: "The MFC mining job contains an invalid hash.")
    }
    let bytes = Array(hex.dropFirst(2).utf8)
    return try stride(from: 0, to: bytes.count, by: 2).map { offset in
        let pair = String(decoding: bytes[offset..<offset + 2], as: UTF8.self)
        guard let value = UInt8(pair, radix: 16) else {
            throw MinerFailure(message: "The MFC mining job contains an invalid hexadecimal value.")
        }
        return value
    }
}

private func words(_ bytes: [UInt8]) -> [UInt32] {
    stride(from: 0, to: bytes.count, by: 4).map { index in
        (UInt32(bytes[index]) << 24) | (UInt32(bytes[index + 1]) << 16)
        | (UInt32(bytes[index + 2]) << 8) | UInt32(bytes[index + 3])
    }
}

private func nonceBytes(_ nonce: UInt64) -> [UInt8] {
    (0..<8).map { UInt8(truncatingIfNeeded: nonce >> (8 * $0)) }
}

private struct MiningJob {
    let work: PowWork
    let header: [UInt8]
    let target: [UInt8]
    let parameters: [UInt32]

    init(work: PowWork) throws {
        self.work = work
        header = try decodeHash(work.preHash)
        target = try decodeHash(work.target)
        parameters = words(header) + words(target)
    }

    func seal(for nonce: UInt64) throws -> String {
        let bytes = nonceBytes(nonce)
        let hash = SHA256.hash(data: Data(header + bytes))
        guard !target.lexicographicallyPrecedes(hash) else {
            throw MinerFailure(message: "The Metal solution failed SHA-256 verification.")
        }
        return "0x" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}

private final class MetalScanner {
    let deviceName: String
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let input: MTLBuffer
    private let match: MTLBuffer
    private let digests: MTLBuffer

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw MinerFailure(message: "No Metal GPU is available.")
        }
        let library = try device.makeLibrary(source: shader, options: nil)
        guard let kernel = library.makeFunction(name: "scanWork"),
              let input = device.makeBuffer(length: 27 * 4, options: .storageModeShared),
              let match = device.makeBuffer(length: 4, options: .storageModeShared),
              let digests = device.makeBuffer(length: 64, options: .storageModeShared) else {
            throw MinerFailure(message: "Could not prepare Metal mining.")
        }
        deviceName = device.name
        self.queue = queue
        pipeline = try device.makeComputePipelineState(function: kernel)
        self.input = input
        self.match = match
        self.digests = digests
    }

    func scan(_ jobWords: [UInt32], from nonce: UInt64, count: Int) throws -> UInt64? {
        let parameters = jobWords + [
            UInt32(truncatingIfNeeded: nonce), UInt32(truncatingIfNeeded: nonce >> 32), UInt32(count),
        ] + midstate(jobWords[0..<8])
        parameters.withUnsafeBytes { bytes in
            input.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        let found = match.contents().assumingMemoryBound(to: UInt32.self)
        found.pointee = UInt32.max
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw MinerFailure(message: "Could not start Metal mining.")
        }
        let width = min(pipeline.maxTotalThreadsPerThreadgroup, 256)
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBuffer(match, offset: 0, index: 1)
        encoder.setBuffer(digests, offset: 0, index: 2)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else {
            throw command.error ?? MinerFailure(message: "Metal mining was interrupted.")
        }
        return found.pointee == UInt32.max ? nil : nonce &+ UInt64(found.pointee)
    }

    func selfTest() throws {
        let header = (0..<32).map { UInt8($0) }
        let start: UInt64 = 0x1234_5678_ffff_ffc0
        let expected = (0..<128).map { offset in
            Array(SHA256.hash(data: Data(header + nonceBytes(start &+ UInt64(offset)))))
        }
        let target = expected.min { $0.lexicographicallyPrecedes($1) }!
        let expectedNonce = start &+ UInt64(expected.firstIndex(of: target)!)
        let nonce = try scan(words(header) + words(target), from: start, count: expected.count)
        let sample = digests.contents().assumingMemoryBound(to: UInt32.self)
        guard nonce == expectedNonce,
              Array(UnsafeBufferPointer(start: sample, count: 8)) == words(expected[0]),
              Array(UnsafeBufferPointer(start: sample + 8, count: 8)) == words(expected[expected.count - 1]) else {
            throw MinerFailure(message: "The Metal SHA-256 self-test failed.")
        }
    }
}

private struct RPCQuery: Encodable {
    let jsonrpc = "2.0"
    let id = 1
    let method: String
    let params: [String]
}

private struct RPCReply<Value: Decodable>: Decodable {
    struct Problem: Decodable { let message: String }
    let result: Value?
    let error: Problem?
}

private final class LocalRequests: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct NodeRPC {
    let url: URL
    let session: URLSession

    init(port: UInt16) {
        url = URL(string: "http://127.0.0.1:\(port)")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        session = URLSession(configuration: configuration, delegate: LocalRequests(), delegateQueue: nil)
    }

    func call<Value: Decodable>(_ type: Value.Type, method: String, parameters: [String] = []) async throws -> Value? {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(RPCQuery(method: method, params: parameters))
        let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, let response {
                    continuation.resume(returning: (data, response))
                } else {
                    continuation.resume(throwing: MinerFailure(message: "No response from the local MFC node."))
                }
            }.resume()
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw MinerFailure(message: "The local MFC node is not responding.")
        }
        let reply = try JSONDecoder().decode(RPCReply<Value>.self, from: data)
        if let error = reply.error { throw MinerFailure(message: error.message) }
        return reply.result
    }
}

private func report(_ message: String) {
    FileHandle.standardOutput.write(Data("\(message)\n".utf8))
}

private func readLoad(at gate: String) -> Int {
    guard let value = try? String(contentsOfFile: gate, encoding: .utf8),
          let load = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 0 }
    switch load {
    case 25, 50, 75, 100: return load
    case 1: return 100
    default: return 0
    }
}

@MainActor
private func mine(port: UInt16, gate: String) async throws {
    let parent = getppid()
    guard parent > 1 else { return }
    let rpc = NodeRPC(port: port)
    let scanner = try MetalScanner()
    try scanner.selfTest()
    report("MFC_METAL_READY device=\(scanner.deviceName)")

    let batchSize = 4_194_304
    let cycleLength = 0.2
    var load = 0
    var cycleStart = 0.0
    var nextLoadCheck = 0.0
    var nextNonce: UInt64 = 0
    var nextWorkCheck = 0.0
    var job: MiningJob?
    var sampleStart: TimeInterval?
    var sampleHashes = 0

    func canMine() -> Bool {
        getppid() == parent && FileManager.default.fileExists(atPath: gate)
    }

    while getppid() == parent {
        let now = ProcessInfo.processInfo.systemUptime
        let ready = canMine()
        if !ready || now >= nextLoadCheck {
            let requestedLoad = ready ? readLoad(at: gate) : 0
            nextLoadCheck = now + 0.05
            if requestedLoad != load {
                load = requestedLoad
                cycleStart = now
                sampleStart = nil
                sampleHashes = 0
            }
        }
        guard load > 0 else {
            job = nil
            nextWorkCheck = 0
            try await Task.sleep(nanoseconds: 100_000_000)
            continue
        }

        if let start = sampleStart {
            if now - start >= 5 {
                let rate = Double(sampleHashes) / (now - start)
                report("MFC_METAL_HASHRATE load=\(load) hps=\(Int(rate.rounded()))")
                sampleStart = now
                sampleHashes = 0
            }
        } else {
            sampleStart = now
        }

        if now >= nextWorkCheck {
            let work = try? await rpc.call(PowWork.self, method: "mfc_powWork")
            if work != job?.work {
                job = try work.map { try MiningJob(work: $0) }
                nextNonce = UInt64.random(in: UInt64.min...UInt64.max)
            }
            nextWorkCheck = ProcessInfo.processInfo.systemUptime + 0.1
        }
        guard let activeJob = job, canMine() else {
            try await Task.sleep(nanoseconds: 50_000_000)
            continue
        }

        if load < 100 {
            let elapsed = ProcessInfo.processInfo.systemUptime - cycleStart
            let phase = elapsed.truncatingRemainder(dividingBy: cycleLength)
            let activeTime = cycleLength * Double(load) / 100
            if phase >= activeTime {
                // Keep polling for settings and new work during the idle part of the window.
                let idleSeconds = min(cycleLength - phase, 0.05)
                try await Task.sleep(nanoseconds: UInt64(max(idleSeconds, 0) * 1_000_000_000))
                continue
            }
        }

        let solution = try scanner.scan(activeJob.parameters, from: nextNonce, count: batchSize)
        sampleHashes += batchSize
        nextNonce &+= UInt64(batchSize)
        guard let solution, canMine() else { continue }

        let seal = try activeJob.seal(for: solution)
        let current = try? await rpc.call(PowWork.self, method: "mfc_powWork")
        nextWorkCheck = 0
        guard current == activeJob.work, canMine() else { continue }
        let accepted = try? await rpc.call(Bool.self, method: "mfc_submitPowSeal",
                                           parameters: [activeJob.work.bestHash, seal])
        if accepted == true {
            report("MFC_METAL_SEAL accepted=true")
            job = nil
        }
    }
}

@main
private struct MetalMiner {
    @MainActor
    static func main() async {
        let args = CommandLine.arguments
        do {
            guard args.count == 3, let port = UInt16(args[1]), port > 0, args[2].hasPrefix("/") else {
                throw MinerFailure(message: "The Metal miner requires a local port and a control file.")
            }
            try await mine(port: port, gate: args[2])
        } catch {
            report("MFC_METAL_ERROR \(error.localizedDescription)")
            exit(1)
        }
    }
}
