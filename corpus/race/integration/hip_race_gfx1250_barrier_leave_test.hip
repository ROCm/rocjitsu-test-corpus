// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include "race_test_support.hpp"

#include <cstdint>
#include <vector>

namespace {

using Gfx1250RaceTest = rocjitsu::test::RaceTestBase;

constexpr int kWave = 32;
constexpr int kThreads = 3 * kWave;
constexpr int kTileBytes = kWave * sizeof(int);

__device__ int wave() { return __builtin_amdgcn_readfirstlane(threadIdx.x) / kWave; }
__device__ int lane() { return threadIdx.x % kWave; }
__device__ uint32_t tileSlot() { return lane() * sizeof(int); }
__device__ void waitDscnt() { asm volatile("s_wait_dscnt 0" ::: "memory"); }
__device__ void workgroupBarrier() {
  asm volatile("s_barrier_signal -1\ns_barrier_wait -1" ::: "memory");
}
__device__ void namedLeave() { asm volatile("s_barrier_leave\ns_wait_kmcnt 0" ::: "scc", "memory"); }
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

void expectOldOrNewTile(const int *out) {
  std::vector<int> values(kWave);
  RACE_HIP_CHECK(hipMemcpy(values.data(), out, kTileBytes, hipMemcpyDeviceToHost));
  for (int i = 0; i < kWave; ++i)
    EXPECT_TRUE(values[i] == -1 || values[i] == 100 + i) << "lane " << i << " read " << values[i];
}

rocjitsu::test::RaceExpectation readConflict(int wave) {
  return {.type = "LDS", .access = "read", .wave = wave, .lane = 0,
          .producer = "ds_store_b32", .consumer = "ds_load_b32"};
}
rocjitsu::test::RaceExpectation writeConflict(int wave) {
  return {.type = "LDS", .access = "write", .wave = wave, .lane = 0,
          .producer = "ds_load_b32", .consumer = "ds_store_b32"};
}

enum class WriterCase { Ordered, StoreAfterLeave, ReaderSkipsWait, OptionalLeave, OptionalSignal };

// With three waves only wave 0 signals, so wave 2 needs wave 1 to leave.
// A fourth wave can instead supply the second signal before wave 1 writes.
template <WriterCase Test, int Threads = kThreads>
__global__ __attribute__((amdgpu_flat_work_group_size(Threads, Threads))) void
named_leave_writer_kernel(int *out) {
  __shared__ __amdgpu_named_workgroup_barrier_t ready;
  if (wave() == 0)
    __builtin_amdgcn_s_barrier_init(&ready, 2);
  if (Test != WriterCase::Ordered && wave() == 1) {
    ldsWrite(tileSlot(), -1);
    waitDscnt();
  }
  __builtin_amdgcn_s_barrier_join(&ready);
  workgroupBarrier();

  if (wave() == 0) {
    __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
  } else if (wave() == 1) {
    if constexpr (Test == WriterCase::StoreAfterLeave)
      namedLeave();
    ldsWrite(tileSlot(), 100 + lane());
    waitDscnt();
    if constexpr (Test == WriterCase::OptionalSignal)
      __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
    else if constexpr (Test != WriterCase::StoreAfterLeave)
      namedLeave();
  } else if (wave() == 2) {
    if constexpr (Test != WriterCase::ReaderSkipsWait)
      namedWait();
    out[lane()] = ldsReadAndWait(tileSlot());
  } else if constexpr (Threads == 4 * kWave) {
    // Favor a run in which the writer releases the reader. The delay gives
    // no ordering guarantee, so the detector must still report the race.
    asm volatile(".rept 64\ns_nop 0\n.endr" ::: "memory");
    __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
  }
  workgroupBarrier();
}

TEST_F(Gfx1250RaceTest, named_leave_orders_writer) {
  int *out = allocFilled<int>(kWave, -7);
  named_leave_writer_kernel<WriterCase::Ordered><<<1, kThreads, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, tileValues());
  RACE_HIP_CHECK(hipFree(out));
}

TEST_F(Gfx1250RaceTest, named_store_after_leave_race) {
  int *out = allocFilled<int>(kWave, -7);
  named_leave_writer_kernel<WriterCase::StoreAfterLeave><<<1, kThreads, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({readConflict(2), writeConflict(1)});
  expectOldOrNewTile(out);
  RACE_HIP_CHECK(hipFree(out));
}

TEST_F(Gfx1250RaceTest, named_leave_peer_skips_wait_race) {
  int *out = allocFilled<int>(kWave, -7);
  named_leave_writer_kernel<WriterCase::ReaderSkipsWait><<<1, kThreads, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({readConflict(2), writeConflict(1)});
  expectOldOrNewTile(out);
  RACE_HIP_CHECK(hipFree(out));
}

TEST_F(Gfx1250RaceTest, named_optional_leave_race) {
  int *out = allocFilled<int>(kWave, -7);
  named_leave_writer_kernel<WriterCase::OptionalLeave, 4 * kWave><<<1, 4 * kWave, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({readConflict(2), writeConflict(1)});
  expectOldOrNewTile(out);
  RACE_HIP_CHECK(hipFree(out));
}

TEST_F(Gfx1250RaceTest, named_optional_signal_race) {
  int *out = allocFilled<int>(kWave, -7);
  named_leave_writer_kernel<WriterCase::OptionalSignal, 4 * kWave><<<1, 4 * kWave, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({readConflict(2), writeConflict(1)});
  expectOldOrNewTile(out);
  RACE_HIP_CHECK(hipFree(out));
}

// Wave 1 writes after its signal. Both signals and its later LEAVE are required.
__global__ __attribute__((amdgpu_flat_work_group_size(kThreads, kThreads))) void
named_signal_then_leave_kernel(int *out) {
  __shared__ __amdgpu_named_workgroup_barrier_t ready;
  if (wave() == 0)
    __builtin_amdgcn_s_barrier_init(&ready, 3);
  __builtin_amdgcn_s_barrier_join(&ready);
  workgroupBarrier();

  if (wave() == 0) {
    __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
  } else if (wave() == 1) {
    __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
    ldsWrite(tileSlot(), 100 + lane());
    waitDscnt();
    namedLeave();
  } else {
    namedWait();
    out[lane()] = ldsReadAndWait(tileSlot());
  }
  workgroupBarrier();
}

TEST_F(Gfx1250RaceTest, named_signal_then_leave_orders_later_write) {
  int *out = allocFilled<int>(kWave, -7);
  named_signal_then_leave_kernel<<<1, kThreads, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, tileValues());
  RACE_HIP_CHECK(hipFree(out));
}

// Wave 1 must finish its read and leave before wave 2 can overwrite the tile.
template <bool DrainBeforeLeave>
__global__ __attribute__((amdgpu_flat_work_group_size(kThreads, kThreads))) void
named_leave_read_kernel(int *out) {
  __shared__ __amdgpu_named_workgroup_barrier_t ready;
  if (wave() == 0)
    __builtin_amdgcn_s_barrier_init(&ready, 2);
  if (wave() == 1) {
    ldsWrite(tileSlot(), 100 + lane());
    waitDscnt();
  }
  __builtin_amdgcn_s_barrier_join(&ready);
  workgroupBarrier();

  if (wave() == 0) {
    __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
  } else if (wave() == 1) {
    int value;
    asm volatile("ds_load_b32 %0, %1" : "=v"(value) : "v"(tileSlot()) : "memory");
    if constexpr (DrainBeforeLeave)
      waitDscnt();
    namedLeave();
    if constexpr (!DrainBeforeLeave)
      waitDscnt();
    out[lane()] = value;
  } else {
    namedWait();
    ldsWrite(tileSlot(), -1);
    waitDscnt();
  }
  workgroupBarrier();
}

TEST_F(Gfx1250RaceTest, named_leave_orders_read_before_overwrite) {
  int *out = allocFilled<int>(kWave, -7);
  named_leave_read_kernel<true><<<1, kThreads, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, tileValues());
  RACE_HIP_CHECK(hipFree(out));
}

TEST_F(Gfx1250RaceTest, named_leave_read_late_drain_race) {
  int *out = allocFilled<int>(kWave, -7);
  named_leave_read_kernel<false><<<1, kThreads, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(writeConflict(2));
  expectOldOrNewTile(out);
  RACE_HIP_CHECK(hipFree(out));
}

// After the rendezvous, wave 0 can release wave 3 by itself. Waves 1 and 2
// can release it without the writer only if a final INIT could have set two.
template <unsigned OtherThreshold>
__global__ __attribute__((amdgpu_flat_work_group_size(4 * kWave, 4 * kWave))) void
named_final_threshold_kernel(int *out) {
  __shared__ __amdgpu_named_workgroup_barrier_t ready;
  if (wave() == 0) {
    __builtin_amdgcn_s_barrier_init(&ready, 2);
    ldsWrite(tileSlot(), -1);
    waitDscnt();
  }
  __builtin_amdgcn_s_barrier_join(&ready);
  workgroupBarrier();

  if (wave() == 0) {
    __builtin_amdgcn_s_barrier_signal_var(&ready, 2);
    __builtin_amdgcn_s_barrier_init(&ready, 0);
    __builtin_amdgcn_s_barrier_init(&ready, 4);
  } else if (wave() == 1) {
    __builtin_amdgcn_s_barrier_init(&ready, 0);
    __builtin_amdgcn_s_barrier_init(&ready, 0);
  } else if (wave() == 2) {
    __builtin_amdgcn_s_barrier_init(&ready, 0);
    __builtin_amdgcn_s_barrier_init(&ready, OtherThreshold);
  }
  workgroupBarrier();

  if (wave() == 0) {
    ldsWrite(tileSlot(), 100 + lane());
    waitDscnt();
    __builtin_amdgcn_s_barrier_signal_var(&ready, 1);
  } else if (wave() < 3) {
    // Give the writer time to signal first. This order returns its new data
    // even when the two peers could have released the reader on their own.
    asm volatile(".rept 64\ns_nop 0\n.endr" ::: "memory");
    __builtin_amdgcn_s_barrier_signal_var(&ready, 0);
  } else {
    namedWait();
    out[lane()] = ldsReadAndWait(tileSlot());
  }
  workgroupBarrier();
}

TEST_F(Gfx1250RaceTest, named_final_threshold_requires_writer) {
  int *out = allocFilled<int>(kWave, -7);
  named_final_threshold_kernel<4><<<1, 4 * kWave, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, tileValues());
  RACE_HIP_CHECK(hipFree(out));
}

TEST_F(Gfx1250RaceTest, named_final_threshold_optional_writer_race) {
  int *out = allocFilled<int>(kWave, -7);
  named_final_threshold_kernel<2><<<1, 4 * kWave, kTileBytes>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({readConflict(3), writeConflict(0)});
  expectOldOrNewTile(out);
  RACE_HIP_CHECK(hipFree(out));
}

} // namespace
