// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include <hip/hip_runtime_api.h>

#include <cstdint>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
void check(hipError_t status) {
  if (status != hipSuccess)
    throw std::runtime_error(hipGetErrorString(status));
}

void select_device() {
  int count = 0;
  check(hipGetDeviceCount(&count));
  for (int i = 0; i < count; ++i) {
    hipDeviceProp_t properties{};
    check(hipGetDeviceProperties(&properties, i));
    const std::string arch(properties.gcnArchName);
    if (arch == "gfx1151" || arch.rfind("gfx1151:", 0) == 0) {
      check(hipSetDevice(i));
      return;
    }
  }
  throw std::runtime_error("No gfx1151 device is visible");
}
} // namespace

int main(int argc, char **argv) {
  try {
    const std::string wave = argc == 2 ? argv[1] : "";
    if (wave != "32" && wave != "64")
      throw std::runtime_error("Usage: vgpr_pool 32|64");
    select_device();
    const auto directory =
        std::filesystem::canonical("/proc/self/exe").parent_path();
    const auto path = directory / ("vgpr_pool_wave" + wave + ".hsaco");
    hipModule_t module;
    hipFunction_t kernel;
    check(hipModuleLoad(&module, path.c_str()));
    check(hipModuleGetFunction(&kernel, module, "vgpr_pool"));

    constexpr unsigned threads = 512;
    constexpr unsigned registers = 192;
    std::vector<uint32_t> results(threads * registers);
    const auto bytes = results.size() * sizeof(uint32_t);
    void *output = nullptr;
    check(hipMalloc(&output, bytes));
    check(hipMemset(output, 0xff, bytes));
    void *args[] = {&output};
    check(hipModuleLaunchKernel(kernel, 1, 1, 1, threads, 1, 1, 0, nullptr,
                                args, nullptr));
    check(hipMemcpy(results.data(), output, bytes, hipMemcpyDeviceToHost));
    check(hipFree(output));
    check(hipModuleUnload(module));

    for (unsigned id = 0; id < threads; ++id) {
      for (unsigned reg = 0; reg < registers; ++reg) {
        const uint32_t expected = reg == 0 ? id * registers * 4 : id * 256 + reg;
        const uint32_t actual = results[id * registers + reg];
        if (actual != expected) {
          std::cerr << "FAIL wave" << wave << " thread " << id << " v" << reg
                    << " expected " << expected << " got " << actual << '\n';
          return 1;
        }
      }
    }
    std::cout << "PASS gfx1151 CU mode wave" << wave << ", " << threads
              << " work-items, " << registers << " VGPRs\n";
    return 0;
  } catch (const std::exception &error) {
    std::cerr << "vgpr_pool: " << error.what() << '\n';
    return 1;
  }
}
