#pragma once

// Compiled after the common MFC mining protocol and host SHA-256 helpers.
#include "OpenClBackend.h"

namespace {

using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

void validateDevice(mfc::OpenClBackend& gpu) {
    std::vector<uint8_t> input(32);
    for (size_t index = 0; index < input.size(); ++index) input[index] = static_cast<uint8_t>(index);
    const auto words = bigEndianWords(input);
    constexpr auto maxNonce = std::numeric_limits<uint64_t>::max();
    const std::vector<uint64_t> nonces = {0, 1, 255, 256, 0xffffffffULL, 0x100000000ULL, 0x123456789abcdefULL, maxNonce};
    const auto digests = gpu.digests(words, nonces);
    for (size_t index = 0; index < nonces.size(); ++index) {
        const auto digest = referenceHash(input, nonces[index]);
        const auto expected = bigEndianWords(std::vector<uint8_t>(digest.begin(), digest.end()));
        if (!std::equal(expected.begin(), expected.end(), digests.begin() + index * 8)) {
            throw std::runtime_error("AMD OpenCL SHA-256 failed the device self-test");
        }
    }

    // Every digest meets this target. The first nonce must survive the 64-bit wrap.
    const std::vector<uint32_t> permissiveTarget(8, std::numeric_limits<uint32_t>::max());
    if (gpu.mine(words, permissiveTarget, maxNonce) != maxNonce) {
        throw std::runtime_error("AMD OpenCL failed the search self-test");
    }
    std::cout << "self-test: " << nonces.size() << "/" << nonces.size()
              << " AMD GPU hashes match reference SHA-256; search passed\n" << std::flush;
}

struct Work {
    std::string bestHash;
    std::vector<uint8_t> preHash;
    std::vector<uint32_t> words;
    std::vector<uint32_t> target;
};

std::optional<Work> requestWork(const std::string& url) {
    const auto response = rpcPost(url, "mfc_powWork", "[]");
    if (response.find("\"result\":null") != std::string::npos) return std::nullopt;
    auto bestHash = jsonField(response, "bestHash");
    parseHex(bestHash, 32);
    auto preHash = parseHex(jsonField(response, "preHash"), 32);
    auto words = bigEndianWords(preHash);
    auto target = bigEndianWords(parseHex(jsonField(response, "target"), 32));
    return Work{std::move(bestHash), std::move(preHash), std::move(words), std::move(target)};
}

void submitSeal(const std::string& url, const Work& work, uint64_t nonce) {
    const auto digest = referenceHash(work.preHash, nonce);
    if (!hostMeetsTarget(digest, work.target)) {
        throw std::runtime_error("AMD OpenCL returned an invalid seal");
    }
    const auto seal = sealHex(nonce);
    try {
        const auto result = rpcPost(url, "mfc_submitPowSeal", "[\"" + work.bestHash + "\",\"" + seal + "\"]");
        std::cout << (result.find("\"result\":true") != std::string::npos ? "accepted: " : "stale or rejected: ")
                  << work.bestHash << " · " << seal << "\n" << std::flush;
    } catch (const std::exception& error) {
        std::cerr << "online error: " << error.what() << "\n";
    }
}

void runOpenCl(mfc::OpenClBackend& gpu, const std::string& url, const std::string& gatePath) {
    uint64_t nonce = randomNonce();
    uint64_t attempts = 0;
    int previousLoad = -1;
    auto sampledAt = Clock::now();
    auto refreshAt = sampledAt;
    std::optional<Work> work;

    while (true) {
        const int load = readGate(gatePath);
        const auto now = Clock::now();
        if (load != previousLoad) {
            previousLoad = load;
            attempts = 0;
            sampledAt = now;
            if (load == 0) {
                work.reset();
                refreshAt = now;
                std::cout << "MFC_OPENCL_HASHRATE load=0 hps=0\n" << std::flush;
            }
        }
        if (now - sampledAt >= 5s) {
            const auto elapsed = std::chrono::duration<double>(now - sampledAt).count();
            std::cout << "MFC_OPENCL_HASHRATE load=" << load << " hps="
                      << static_cast<uint64_t>(attempts / elapsed) << "\n" << std::flush;
            attempts = 0;
            sampledAt = now;
        }
        if (load == 0) {
            std::this_thread::sleep_for(100ms);
            continue;
        }

        if (now >= refreshAt) {
            try {
                work = requestWork(url);
                refreshAt = Clock::now() + (work ? 100ms : 1s);
            } catch (const std::exception& error) {
                work.reset();
                refreshAt = Clock::now() + 2s;
                std::cerr << "online error: " << error.what() << "\n";
            }
        }
        if (!work) {
            std::this_thread::sleep_for(100ms);
            continue;
        }
        if (readGate(gatePath) == 0) continue;

        const auto batchStart = Clock::now();
        const auto result = gpu.mine(work->words, work->target, nonce);
        const auto batchDuration = std::chrono::duration<double>(Clock::now() - batchStart);
        nonce += gpu.attemptsPerBatch();
        attempts += gpu.attemptsPerBatch();
        if (result && readGate(gatePath) != 0) {
            submitSeal(url, *work, *result);
            refreshAt = Clock::now();
        }
        if (load < 100) std::this_thread::sleep_for(batchDuration * ((100.0 - load) / load));
    }
}

} // namespace

int main(int argc, char** argv) {
    try {
        if (argc == 2 && std::string(argv[1]) == "--host-self-test") {
            return hostSelfTest() ? 0 : 1;
        }

        bool validateOnly = false;
        unsigned deviceIndex = 0;
        std::string rpcUrl;
        std::string gatePath;
        for (int index = 1; index < argc; ++index) {
            const std::string option = argv[index];
            if (option == "--validate-only") {
                validateOnly = true;
                continue;
            }
            if (option != "--rpc" && option != "--gate" && option != "--device") {
                throw std::runtime_error("Unknown option " + option);
            }
            if (++index >= argc) throw std::runtime_error("Missing value for " + option);
            if (option == "--rpc") rpcUrl = argv[index];
            if (option == "--gate") gatePath = argv[index];
            if (option == "--device") {
                const auto parsed = unsignedInteger(argv[index], "--device");
                if (parsed > std::numeric_limits<unsigned>::max()) {
                    throw std::runtime_error("Invalid AMD GPU index");
                }
                deviceIndex = static_cast<unsigned>(parsed);
            }
        }
        if (!validateOnly) {
            if (rpcUrl.empty()) throw std::runtime_error("Use --rpc http://127.0.0.1:PORT or --validate-only");
            if (parseHttpEndpoint(rpcUrl).host != "127.0.0.1") {
                throw std::runtime_error("AMD OpenCL requires a local node RPC at 127.0.0.1");
            }
        }
        mfc::OpenClBackend gpu(deviceIndex);
        std::cout << "AMD OpenCL device: " << gpu.name() << " · batch " << gpu.attemptsPerBatch() << "\n" << std::flush;
        validateDevice(gpu);
        if (!validateOnly) {
            WinsockGuard winsock;
            runOpenCl(gpu, rpcUrl, gatePath);
        }
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "AMD OpenCL error: " << error.what() << "\n";
        return 1;
    }
}
