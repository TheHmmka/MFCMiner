#pragma once

#define CL_TARGET_OPENCL_VERSION 120
#include <CL/cl.h>
#include <windows.h>

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "OpenClKernel.h"

namespace mfc {
namespace opencl_detail {

class Library {
public:
    Library() : handle_(LoadLibraryExW(L"OpenCL.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32)) {
        if (!handle_) throw std::runtime_error("OpenCL.dll is missing. Install the AMD Radeon driver.");
    }

    ~Library() { FreeLibrary(handle_); }
    Library(const Library&) = delete;
    Library& operator=(const Library&) = delete;

    template<typename Function>
    Function load(const char* name) const {
        const auto address = GetProcAddress(handle_, name);
        if (!address) throw std::runtime_error(std::string("OpenCL.dll is missing ") + name);
        return reinterpret_cast<Function>(address);
    }

private:
    HMODULE handle_;
};

struct Api {
    Library library;
#define MFC_BIND_CL(name) decltype(&::name) name = library.load<decltype(&::name)>(#name)
    MFC_BIND_CL(clGetPlatformIDs);
    MFC_BIND_CL(clGetDeviceIDs);
    MFC_BIND_CL(clGetDeviceInfo);
    MFC_BIND_CL(clCreateContext);
    MFC_BIND_CL(clReleaseContext);
    MFC_BIND_CL(clCreateCommandQueue);
    MFC_BIND_CL(clReleaseCommandQueue);
    MFC_BIND_CL(clCreateProgramWithSource);
    MFC_BIND_CL(clBuildProgram);
    MFC_BIND_CL(clGetProgramBuildInfo);
    MFC_BIND_CL(clReleaseProgram);
    MFC_BIND_CL(clCreateKernel);
    MFC_BIND_CL(clReleaseKernel);
    MFC_BIND_CL(clSetKernelArg);
    MFC_BIND_CL(clCreateBuffer);
    MFC_BIND_CL(clReleaseMemObject);
    MFC_BIND_CL(clEnqueueWriteBuffer);
    MFC_BIND_CL(clEnqueueReadBuffer);
    MFC_BIND_CL(clEnqueueNDRangeKernel);
#undef MFC_BIND_CL
};

inline void check(cl_int status, const char* operation) {
    if (status != CL_SUCCESS) {
        throw std::runtime_error(std::string(operation) + " failed (OpenCL " + std::to_string(status) + ")");
    }
}

} // namespace opencl_detail

class OpenClBackend {
public:
    explicit OpenClBackend(unsigned deviceIndex) {
        try {
            initialize(deviceIndex);
        } catch (...) {
            releaseResources();
            throw;
        }
    }

    ~OpenClBackend() { releaseResources(); }
    OpenClBackend(const OpenClBackend&) = delete;
    OpenClBackend& operator=(const OpenClBackend&) = delete;

    const std::string& name() const { return name_; }
    uint64_t attemptsPerBatch() const { return batch_; }

    std::vector<uint32_t> digests(const std::vector<uint32_t>& preHash, const std::vector<uint64_t>& nonces) {
        if (preHash.size() != hashWords || nonces.empty() || nonces.size() > validationCapacity) {
            throw std::runtime_error("Invalid AMD OpenCL validation input");
        }
        upload(preHash_, preHash.data(), hashBytes);
        upload(nonces_, nonces.data(), nonces.size() * sizeof(uint64_t));
        const auto count = static_cast<cl_uint>(nonces.size());
        setArgument(digestKernel_, 0, preHash_);
        setArgument(digestKernel_, 1, nonces_);
        setArgument(digestKernel_, 2, digests_);
        setArgument(digestKernel_, 3, count);
        launch(digestKernel_, count);
        std::vector<uint32_t> output(nonces.size() * hashWords);
        download(digests_, output.data(), output.size() * sizeof(uint32_t));
        return output;
    }

    std::optional<uint64_t> mine(const std::vector<uint32_t>& preHash,
                                 const std::vector<uint32_t>& target, uint64_t base) {
        if (preHash.size() != hashWords || target.size() != hashWords) {
            throw std::runtime_error("Invalid AMD OpenCL mining input");
        }
        constexpr auto notFound = std::numeric_limits<cl_uint>::max();
        auto offset = notFound;
        upload(preHash_, preHash.data(), hashBytes);
        upload(target_, target.data(), hashBytes);
        upload(found_, &offset, sizeof(offset));
        const auto firstNonce = static_cast<cl_ulong>(base);
        setArgument(mineKernel_, 0, preHash_);
        setArgument(mineKernel_, 1, target_);
        setArgument(mineKernel_, 2, firstNonce);
        setArgument(mineKernel_, 3, batch_);
        setArgument(mineKernel_, 4, found_);
        launch(mineKernel_, batch_);
        download(found_, &offset, sizeof(offset));
        if (offset == notFound) return std::nullopt;
        if (offset >= batch_) throw std::runtime_error("AMD OpenCL returned an invalid nonce offset");
        return base + static_cast<uint64_t>(offset);
    }

private:
    static constexpr size_t hashWords = 8;
    static constexpr size_t hashBytes = hashWords * sizeof(uint32_t);
    static constexpr size_t validationCapacity = 32;

    opencl_detail::Api api_;
    cl_device_id device_{};
    cl_context context_{};
    cl_command_queue queue_{};
    cl_program program_{};
    cl_kernel digestKernel_{};
    cl_kernel mineKernel_{};
    cl_mem preHash_{};
    cl_mem nonces_{};
    cl_mem digests_{};
    cl_mem target_{};
    cl_mem found_{};
    cl_uint batch_{};
    std::string name_;

    cl_device_id selectDevice(unsigned index) const {
        constexpr cl_uint amdVendorId = 0x1002;
        cl_uint platformCount = 0;
        if (api_.clGetPlatformIDs(0, nullptr, &platformCount) != CL_SUCCESS || platformCount == 0) {
            throw std::runtime_error("No OpenCL platform found. Check the AMD Radeon driver.");
        }
        std::vector<cl_platform_id> platforms(platformCount);
        opencl_detail::check(api_.clGetPlatformIDs(platformCount, platforms.data(), nullptr), "List OpenCL platforms");
        std::vector<std::pair<cl_device_id, cl_bool>> devices;
        for (const auto platform : platforms) {
            cl_uint count = 0;
            if (api_.clGetDeviceIDs(platform, CL_DEVICE_TYPE_GPU, 0, nullptr, &count) != CL_SUCCESS || count == 0) continue;
            std::vector<cl_device_id> candidates(count);
            opencl_detail::check(api_.clGetDeviceIDs(platform, CL_DEVICE_TYPE_GPU, count, candidates.data(), nullptr),
                                 "List OpenCL GPUs");
            for (const auto candidate : candidates) {
                cl_uint vendorId = 0;
                cl_bool littleEndian = CL_FALSE;
                if (api_.clGetDeviceInfo(candidate, CL_DEVICE_VENDOR_ID, sizeof(vendorId), &vendorId, nullptr) != CL_SUCCESS ||
                    vendorId != amdVendorId ||
                    api_.clGetDeviceInfo(candidate, CL_DEVICE_ENDIAN_LITTLE, sizeof(littleEndian), &littleEndian, nullptr) != CL_SUCCESS ||
                    littleEndian != CL_TRUE) continue;
                cl_bool unifiedMemory = CL_TRUE;
                api_.clGetDeviceInfo(candidate, CL_DEVICE_HOST_UNIFIED_MEMORY, sizeof(unifiedMemory), &unifiedMemory, nullptr);
                devices.emplace_back(candidate, unifiedMemory);
            }
        }
        std::stable_sort(devices.begin(), devices.end(), [](const auto& a, const auto& b) { return a.second < b.second; });
        if (devices.empty()) throw std::runtime_error("No compatible AMD OpenCL GPU found. Check the AMD Radeon driver.");
        if (index >= devices.size()) throw std::runtime_error("AMD OpenCL GPU index is out of range.");
        return devices[index].first;
    }

    void initialize(unsigned deviceIndex) {
        using opencl_detail::check;
        device_ = selectDevice(deviceIndex);
        size_t nameSize = 0;
        check(api_.clGetDeviceInfo(device_, CL_DEVICE_NAME, 0, nullptr, &nameSize), "Read AMD GPU name length");
        if (nameSize != 0) {
            name_.resize(nameSize);
            check(api_.clGetDeviceInfo(device_, CL_DEVICE_NAME, name_.size(), name_.data(), nullptr), "Read AMD GPU name");
            if (name_.back() == '\0') name_.pop_back();
        }
        if (name_.empty()) name_ = "AMD OpenCL GPU";

        cl_uint computeUnits = 0;
        check(api_.clGetDeviceInfo(device_, CL_DEVICE_MAX_COMPUTE_UNITS, sizeof(computeUnits), &computeUnits, nullptr),
              "Read AMD compute units");
        // Bound each launch for display GPUs and scale down on smaller devices.
        batch_ = std::clamp(computeUnits, 1u, 32u) * 32768u;

        cl_platform_id platform{};
        check(api_.clGetDeviceInfo(device_, CL_DEVICE_PLATFORM, sizeof(platform), &platform, nullptr), "Read OpenCL platform");
        const cl_context_properties properties[] = {CL_CONTEXT_PLATFORM, reinterpret_cast<cl_context_properties>(platform), 0};
        cl_int status = CL_SUCCESS;
        context_ = api_.clCreateContext(properties, 1, &device_, nullptr, nullptr, &status);
        check(status, "Create OpenCL context");
        queue_ = api_.clCreateCommandQueue(context_, device_, 0, &status);
        check(status, "Create OpenCL command queue");
        const char* source = opencl_detail::kernelSource;
        const size_t length = sizeof(opencl_detail::kernelSource) - 1;
        program_ = api_.clCreateProgramWithSource(context_, 1, &source, &length, &status);
        check(status, "Create OpenCL program");
        status = api_.clBuildProgram(program_, 1, &device_, "-cl-std=CL1.2", nullptr, nullptr);
        if (status != CL_SUCCESS) {
            size_t logSize = 0;
            api_.clGetProgramBuildInfo(program_, device_, CL_PROGRAM_BUILD_LOG, 0, nullptr, &logSize);
            std::string log(logSize, '\0');
            if (logSize != 0) api_.clGetProgramBuildInfo(program_, device_, CL_PROGRAM_BUILD_LOG, log.size(), log.data(), nullptr);
            throw std::runtime_error("Build AMD OpenCL kernels failed (OpenCL " + std::to_string(status) + "): " + log.c_str());
        }
        digestKernel_ = api_.clCreateKernel(program_, "digest_kernel", &status);
        check(status, "Create OpenCL validation kernel");
        mineKernel_ = api_.clCreateKernel(program_, "mine_kernel", &status);
        check(status, "Create OpenCL mining kernel");
        preHash_ = createBuffer(CL_MEM_READ_ONLY, hashBytes);
        target_ = createBuffer(CL_MEM_READ_ONLY, hashBytes);
        nonces_ = createBuffer(CL_MEM_READ_ONLY, validationCapacity * sizeof(uint64_t));
        digests_ = createBuffer(CL_MEM_WRITE_ONLY, validationCapacity * hashBytes);
        found_ = createBuffer(CL_MEM_READ_WRITE, sizeof(cl_uint));
    }

    cl_mem createBuffer(cl_mem_flags flags, size_t size) const {
        cl_int status = CL_SUCCESS;
        const auto buffer = api_.clCreateBuffer(context_, flags, size, nullptr, &status);
        opencl_detail::check(status, "Create OpenCL buffer");
        return buffer;
    }

    void upload(cl_mem buffer, const void* input, size_t size) const {
        opencl_detail::check(api_.clEnqueueWriteBuffer(queue_, buffer, CL_TRUE, 0, size, input, 0, nullptr, nullptr),
                             "Write OpenCL buffer");
    }

    void download(cl_mem buffer, void* output, size_t size) const {
        opencl_detail::check(api_.clEnqueueReadBuffer(queue_, buffer, CL_TRUE, 0, size, output, 0, nullptr, nullptr),
                             "Read OpenCL buffer");
    }

    template<typename T>
    void setArgument(cl_kernel kernel, cl_uint index, const T& value) const {
        opencl_detail::check(api_.clSetKernelArg(kernel, index, sizeof(value), &value), "Set OpenCL kernel argument");
    }

    void launch(cl_kernel kernel, size_t count) const {
        opencl_detail::check(api_.clEnqueueNDRangeKernel(queue_, kernel, 1, nullptr, &count, nullptr, 0, nullptr, nullptr),
                             "Launch OpenCL kernel");
    }

    void releaseResources() noexcept {
        for (const auto buffer : {found_, digests_, nonces_, target_, preHash_}) {
            if (buffer) api_.clReleaseMemObject(buffer);
        }
        if (mineKernel_) api_.clReleaseKernel(mineKernel_);
        if (digestKernel_) api_.clReleaseKernel(digestKernel_);
        if (program_) api_.clReleaseProgram(program_);
        if (queue_) api_.clReleaseCommandQueue(queue_);
        if (context_) api_.clReleaseContext(context_);
    }
};

} // namespace mfc
