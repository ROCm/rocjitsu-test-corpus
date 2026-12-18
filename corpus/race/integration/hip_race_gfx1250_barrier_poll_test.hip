// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include "race_test_support.hpp"

#include <cstdint>
#include <vector>

namespace {

using Gfx1250RaceTest = rocjitsu::test::RaceTestBase;

constexpr int kWave = 32;
constexpr int kThreads = 2 * kWave;
constexpr int kTileBytes = kWave * sizeof(int);

__device__ int wave() { return __builtin_amdgcn_readfirstlane(threadIdx.x) / kWave; }
__device__ int lane() { return threadIdx.x % kWave; }
__device__ uint32_t tileSlot() { return lane() * sizeof(int); }
__device__ void waitDscnt() { asm volatile("s_wait_dscnt 0" ::: "memory"); }
__device__ void workgroupBarrier() {
  asm volatile("s_barrier_signal -1\ns_barrier_wait -1" ::: "memory");
}
__device__ void namedWait() { asm volatile("s_barrier_wait 1" ::: "memory"); }
__device__ void ldsWrite(uint32_t address, int value) {
  asm volatile("ds_store_b32 %0, %1" ::"v"(address), "v"(value) : "memory");
}
__device__ int ldsReadAndWait(uint32_t address) {
  int value;
  asm volatile("ds_load_b32 %0, %1\ns_wait_dscnt 0" : "=v"(value) : "v"(address) : "memory");
  return value;
}

std::vector<int> tileValues() {
  std::vector<int> result(kWave);
  for (int i = 0; i < kWave; ++i)
    result[i] = 100 + i;
  return result;
}

rocjitsu::test::RaceExpectation readConflict(int wave) {
  return {.type = "LDS", .access = "read", .wave = wave, .lane = 0,
          .producer = "ds_store_b32", .consumer = "ds_load_b32"};
}
rocjitsu::test::RaceExpectation writeConflict(int wave) {
  return {.type = "LDS", .access = "write", .wave = wave, .lane = 0,
          .producer = "ds_load_b32", .consumer = "ds_store_b32"};
}

// Both waves join named barrier 1, whose round needs two signals. Wave 0
// stores a tile and signals; wave 1 polls S_GET_BARRIER_STATE until the round
// has counted one signal (CDNA5 ISA 5.6, Table 22), reads the tile, and only
// then signals itself. The count cannot reset before wave 1 signals, so a
// count of one is wave 0's signal. With EarlySignal, wave 0 signals before its
// store, so the same count says nothing about the store.
template <bool EarlySignal>
__global__ __attribute__((amdgpu_flat_work_group_size(kThreads, kThreads))) void
named_arrival_poll_kernel(int *out) {
  __shared__ __amdgpu_named_workgroup_barrier_t ready;
  if (wave() == 0)
    __builtin_amdgcn_s_barrier_init(&ready, 2);
  __builtin_amdgcn_s_barrier_join(&ready);
  workgroupBarrier();
  if (wave() == 0) {
    if constexpr (EarlySignal)
      __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
    ldsWrite(tileSlot(), 100 + lane());
    waitDscnt();
    if constexpr (!EarlySignal)
      __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
    namedWait();
  } else {
    uint32_t state;
    do {
      asm volatile("s_get_barrier_state %0, 1\ns_wait_kmcnt 0" : "=s"(state)::"memory");
    } while (((state >> 16) & 127) != 1);
    out[lane()] = ldsReadAndWait(tileSlot());
    __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
    namedWait();
  }
  workgroupBarrier();
}

TEST_F(Gfx1250RaceTest, named_arrival_poll_orders_write) {
  int *out = allocFilled<int>(kWave, -7);
  named_arrival_poll_kernel<false><<<1, kThreads, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, tileValues());
}

// The read and the store are unordered. Either order is reported: a read
// after the store, or the store after the read.
TEST_F(Gfx1250RaceTest, named_arrival_poll_early_signal_race) {
  named_arrival_poll_kernel<true><<<1, kThreads, kTileBytes>>>(alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({readConflict(1), writeConflict(0)});
}

} // namespace
