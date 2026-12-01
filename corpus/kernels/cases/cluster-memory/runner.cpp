// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include <hip/hip_runtime.h>

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace {
constexpr unsigned kClusterWorkgroups = 2;
constexpr unsigned kWaveLanes = 32;
constexpr unsigned kOutputLanes = kClusterWorkgroups * kWaveLanes;
constexpr std::uint32_t kWordCanary = 0xa5c39e71u;
constexpr int kNoMulticastMask = 0b00;
constexpr int kAllWorkgroupsMask = 0b11;
constexpr int kRank0Mask = 0b01;
constexpr int kRank1Mask = 0b10;

struct ClusterResults {
  std::uint32_t direct[kOutputLanes];
  std::uint32_t no_multicast[kOutputLanes];
  std::uint32_t rank0_mask[kOutputLanes];
  std::uint32_t rank1_mask[kOutputLanes];
  std::uint32_t all_workgroups[kOutputLanes];
  std::uint32_t rank[kClusterWorkgroups];
};

__attribute__((cluster_dims(2, 1, 1))) __global__ void
cluster_memory_kernel(std::int32_t *input, ClusterResults *output) {
  __shared__ std::int32_t no_multicast_lds[kWaveLanes];
  __shared__ std::int32_t rank0_mask_lds[kWaveLanes];
  __shared__ std::int32_t rank1_mask_lds[kWaveLanes];
  __shared__ std::int32_t all_workgroups_lds[kWaveLanes];
  const unsigned lane = threadIdx.x;
  const unsigned workgroup = blockIdx.x;
  const unsigned cluster_rank = __builtin_amdgcn_cluster_workgroup_id_x();

  no_multicast_lds[lane] = static_cast<std::int32_t>(kWordCanary);
  rank0_mask_lds[lane] = static_cast<std::int32_t>(kWordCanary);
  rank1_mask_lds[lane] = static_cast<std::int32_t>(kWordCanary);
  all_workgroups_lds[lane] = static_cast<std::int32_t>(kWordCanary);
  __syncthreads();
  if (lane == 0)
    output->rank[workgroup] = cluster_rank;

  const std::uint32_t direct =
      __builtin_amdgcn_cluster_load_b32(input + lane, 0, kAllWorkgroupsMask);
  asm volatile("s_wait_loadcnt 0" : : : "memory");
  output->direct[workgroup * kWaveLanes + lane] = direct;

  if (cluster_rank == 0)
    __builtin_amdgcn_cluster_load_async_to_lds_b32(input + lane, no_multicast_lds + lane, 0, 0,
                                                   kNoMulticastMask);
  asm volatile("s_wait_asynccnt 0" : : : "memory");
  __builtin_amdgcn_s_cluster_barrier();
  __syncthreads();
  output->no_multicast[workgroup * kWaveLanes + lane] = no_multicast_lds[lane];

  __builtin_amdgcn_cluster_load_async_to_lds_b32(input + lane, rank0_mask_lds + lane, 0, 0,
                                                 kRank0Mask);
  asm volatile("s_wait_asynccnt 0" : : : "memory");
  __builtin_amdgcn_s_cluster_barrier();
  __syncthreads();
  output->rank0_mask[workgroup * kWaveLanes + lane] = rank0_mask_lds[lane];

  __builtin_amdgcn_cluster_load_async_to_lds_b32(input + lane, rank1_mask_lds + lane, 0, 0,
                                                 kRank1Mask);
  asm volatile("s_wait_asynccnt 0" : : : "memory");
  __builtin_amdgcn_s_cluster_barrier();
  __syncthreads();
  output->rank1_mask[workgroup * kWaveLanes + lane] = rank1_mask_lds[lane];

  __builtin_amdgcn_cluster_load_async_to_lds_b32(input + lane, all_workgroups_lds + lane, 0, 0,
                                                 kAllWorkgroupsMask);
  asm volatile("s_wait_asynccnt 0" : : : "memory");
  __builtin_amdgcn_s_cluster_barrier();
  __syncthreads();
  output->all_workgroups[workgroup * kWaveLanes + lane] = all_workgroups_lds[lane];
}

void check_hip(hipError_t status, const char *operation) {
  if (status != hipSuccess) {
    std::fprintf(stderr, "%s: %s\n", operation, hipGetErrorString(status));
    std::exit(EXIT_FAILURE);
  }
}

bool matches(const char *field, std::uint32_t actual, std::uint32_t expected, unsigned workgroup,
             unsigned lane) {
  if (actual == expected)
    return true;
  std::fprintf(stderr, "%s workgroup %u lane %u: got 0x%08x, expected 0x%08x\n", field, workgroup,
               lane, actual, expected);
  return false;
}
} // namespace

int main() {
  int device = 0;
  check_hip(hipGetDevice(&device), "hipGetDevice");
  hipDeviceProp_t properties{};
  check_hip(hipGetDeviceProperties(&properties, device), "hipGetDeviceProperties");
  if (std::strcmp(properties.gcnArchName, "gfx1250") != 0 &&
      std::strncmp(properties.gcnArchName, "gfx1250:", 8) != 0) {
    std::fprintf(stderr, "cluster_memory requires gfx1250, got %s\n", properties.gcnArchName);
    return EXIT_FAILURE;
  }
  if (!properties.clusterLaunch) {
    std::fprintf(stderr, "gfx1250 runtime did not advertise clustered launch\n");
    return EXIT_FAILURE;
  }

  std::array<std::int32_t, kWaveLanes> input{};
  for (unsigned lane = 0; lane < kWaveLanes; ++lane)
    input[lane] = static_cast<std::int32_t>(0x41000000u ^ (lane * 0x00010101u));
  std::int32_t *device_input = nullptr;
  ClusterResults *device_results = nullptr;
  check_hip(hipMalloc(&device_input, sizeof(input)), "allocating cluster input");
  check_hip(hipMalloc(&device_results, sizeof(ClusterResults)), "allocating cluster results");
  check_hip(hipMemcpy(device_input, input.data(), sizeof(input), hipMemcpyHostToDevice),
            "copying cluster input");

  hipLaunchAttribute cluster_attribute{};
  cluster_attribute.id = hipLaunchAttributeClusterDimension;
  cluster_attribute.value.clusterDim.x = kClusterWorkgroups;
  cluster_attribute.value.clusterDim.y = 1;
  cluster_attribute.value.clusterDim.z = 1;

  hipLaunchConfig_t config{};
  config.gridDim = dim3(kClusterWorkgroups, 1, 1);
  config.blockDim = dim3(kWaveLanes, 1, 1);
  config.attrs = &cluster_attribute;
  config.numAttrs = 1;
  check_hip(hipLaunchKernelEx(&config, cluster_memory_kernel, device_input, device_results),
            "launching a two-workgroup cluster");
  check_hip(hipDeviceSynchronize(), "waiting for cluster launch");

  ClusterResults results{};
  check_hip(hipMemcpy(&results, device_results, sizeof(results), hipMemcpyDeviceToHost),
            "copying cluster results");
  check_hip(hipFree(device_results), "freeing cluster results");
  check_hip(hipFree(device_input), "freeing cluster input");

  bool passed = true;
  for (unsigned workgroup = 0; workgroup < kClusterWorkgroups; ++workgroup) {
    passed &= matches("cluster rank", results.rank[workgroup], workgroup, workgroup, 0);
    for (unsigned lane = 0; lane < kWaveLanes; ++lane) {
      const unsigned index = workgroup * kWaveLanes + lane;
      const auto value = static_cast<std::uint32_t>(input[lane]);
      const std::uint32_t rank0 = workgroup == 0 ? value : kWordCanary;
      const std::uint32_t rank1 = workgroup == 1 ? value : kWordCanary;
      passed &= matches("direct cluster load", results.direct[index], value, workgroup, lane);
      passed &= matches("local result", results.no_multicast[index], rank0, workgroup, lane);
      passed &= matches("rank-0 mask", results.rank0_mask[index], rank0, workgroup, lane);
      passed &= matches("rank-1 mask", results.rank1_mask[index], rank1, workgroup, lane);
      passed &= matches("all-ranks mask", results.all_workgroups[index], value, workgroup, lane);
    }
  }
  return passed ? EXIT_SUCCESS : EXIT_FAILURE;
}
