// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include <hip/hip_runtime.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string_view>
#include <vector>

namespace {

void check(hipError_t status, const char *operation) {
  if (status != hipSuccess) {
    std::fprintf(stderr, "%s: %s\n", operation, hipGetErrorString(status));
    std::exit(1);
  }
}

// Keep both device allocations live until both writes finish. A read that
// aliases the other VFIO device then returns that device's distinct pattern.
bool round_trip(int node, int gpu_count, int round, size_t bytes) {
  constexpr size_t guard = 37;
  constexpr uint8_t device_guard = 0xa5;
  constexpr uint8_t host_guard = 0x3c;
  std::array<uint8_t *, 2> devices{};
  std::array<std::vector<uint8_t>, 2> expected;
  for (int gpu = 0; gpu < gpu_count; ++gpu) {
    auto &data = expected[gpu];
    // The inner guard bands are checked on the device and the outer bands
    // on the host. Use different values to expose an over-copy at either end.
    data.assign(4 * guard + bytes, host_guard);
    const uint32_t seed = static_cast<uint32_t>((node * 2 + gpu) * 4 + round) * 0x85ebca6bu;
    for (size_t i = 0; i < bytes; ++i) {
      // The odd multiplier gives every aligned word a distinct value, so
      // two aliased pages cannot pass even if both copies use the same map.
      const uint32_t word = seed + static_cast<uint32_t>(i / 4) * 0x9e3779b9u;
      data[2 * guard + i] = static_cast<uint8_t>(word >> (8 * (i % 4)));
    }
    check(hipSetDevice(gpu), "select GPU for write");
    check(hipMalloc(&devices[gpu], data.size()), "allocate device bytes");
    check(hipMemset(devices[gpu], device_guard, data.size()), "seed device guards");
    check(
        hipMemcpy(devices[gpu] + 2 * guard, data.data() + 2 * guard, bytes, hipMemcpyHostToDevice),
        "copy payload to device");
    std::fill_n(data.begin() + guard, guard, device_guard);
    std::fill_n(data.end() - 2 * guard, guard, device_guard);
  }

  for (int gpu = 0; gpu < gpu_count; ++gpu) {
    const auto &data = expected[gpu];
    std::vector<uint8_t> actual(data.size(), host_guard);
    check(hipSetDevice(gpu), "select GPU for read");
    check(hipMemcpy(actual.data() + guard, devices[gpu] + guard, bytes + 2 * guard,
                    hipMemcpyDeviceToHost),
          "copy payload and guards from device");
    check(hipFree(devices[gpu]), "release device allocation");
    const auto mismatch = std::mismatch(data.begin(), data.end(), actual.begin());
    if (mismatch.first != data.end()) {
      std::fprintf(stderr, "node=%d GPU=%d round=%d offset=%zu expected=%u actual=%u\n", node, gpu,
                   round, static_cast<size_t>(mismatch.first - data.begin()),
                   static_cast<unsigned>(*mismatch.first), static_cast<unsigned>(*mismatch.second));
      return false;
    }
  }
  return true;
}

} // namespace

int main(int argc, char **argv) {
  const bool limited_vram = argc == 3 && std::string_view(argv[2]) == "--limited-vram";
  if ((!limited_vram && argc != 2) || argv[1][0] < '0' || argv[1][0] > '3' || argv[1][1] != '\0') {
    std::fprintf(stderr, "expected a node ordinal in [0, 3] and optional --limited-vram\n");
    return 1;
  }
  const int node = argv[1][0] - '0';
  int gpu_count = 0;
  check(hipGetDeviceCount(&gpu_count), "enumerate HIP devices");
  const int expected_gpus = limited_vram ? 1 : 2;
  if (gpu_count != expected_gpus) {
    std::fprintf(stderr, "expected %d HIP devices, got %d\n", expected_gpus, gpu_count);
    return 1;
  }
  if (limited_vram) {
    void *allocation = nullptr;
    const hipError_t result = hipMalloc(&allocation, 257u << 20);
    if (result != hipErrorOutOfMemory) {
      std::fprintf(stderr, "expected allocation larger than guest VRAM to fail, got %s\n",
                   hipGetErrorString(result));
      if (result == hipSuccess) {
        check(hipFree(allocation), "free unexpected allocation");
      }
      return 1;
    }
    std::puts("limited-vram: oversized allocation rejected");
  }
  constexpr std::array<size_t, 4> sizes{4097, 4u << 20, (4u << 20) + 1, 4u << 20};
  for (size_t round = 0; round < sizes.size(); ++round) {
    if (!round_trip(node, gpu_count, static_cast<int>(round), sizes[round])) {
      return 1;
    }
  }
  std::printf("pod: node=%d copy_gpus=%d rounds=%zu result=PASS\n", node, gpu_count, sizes.size());
  return 0;
}
