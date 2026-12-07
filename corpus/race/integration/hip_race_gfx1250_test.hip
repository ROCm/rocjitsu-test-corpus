// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

/// @file hip_race_gfx1250_test.hip
/// @brief gfx1250 HIP race detector tests: split wait counters, tensor DMA
///        (tensor_load_to_lds, tensor_store_from_lds), async copies
///        (global_load_async_to_lds, global_store_async_from_lds) and split
///        barriers (s_barrier_signal, s_barrier_wait).
///
/// A tensor load writes LDS and a tensor store reads it, asynchronously, until
/// s_wait_tensorcnt retires the transfer. Transfers from one wave complete in
/// issue order and independently of DS operations, but may access LDS out of
/// order, so overlapping transfers from one wave also need a TENSORcnt wait
/// between them. Async copies do the same on ASYNCcnt, with a per-lane LDS
/// address.
/// To order these LDS accesses through a split barrier, the issuing wave
/// completes the access before s_barrier_signal and the other wave accesses
/// LDS after s_barrier_wait. Race cases omit or move a completion wait or a
/// barrier operation. Clean cases also check the data moved; raced values
/// are unconstrained.

#include <gtest/gtest.h>
#include <hip/hip_runtime.h>

#include "race_test_support.hpp"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <type_traits>
#include <vector>

int main(int argc, char **argv) {
  ::testing::InitGoogleTest(&argc, argv);
  int rc = RUN_ALL_TESTS();
  const hipError_t reset_status = hipDeviceReset();
  if (reset_status != hipSuccess) {
    std::fprintf(stderr, "hipDeviceReset failed: %s\n", hipGetErrorString(reset_status));
    return 1;
  }
  return rc;
}

namespace {

using rocjitsu::test::FindingCount;
using rocjitsu::test::RaceExpectation;
using rocjitsu::test::lgkmcnt_capacity_kernel;
using rocjitsu::test::mixed_lgkmcnt_capacity_kernel;

constexpr int kWave = 32; // gfx1250 runs wave32.
/// The ints in one tile: a single row with one int per lane. The tests' tensors
/// are this wide too, unless a case narrows them.
constexpr int kTileElements = kWave;
constexpr int kElementBytes = static_cast<int>(sizeof(int));
constexpr int kTileBytes = kTileElements * kElementBytes;
/// A value no transfer in these tests produces. Memory filled with it shows
/// whether a transfer wrote there.
constexpr int kUnwrittenValue = -7;

using Gfx1250RaceTest = rocjitsu::test::RaceTestBase;

/// `count` consecutive ints starting at `first`.
std::vector<int> range(int first, int count = kTileElements) {
  std::vector<int> values(count);
  for (int index = 0; index < count; ++index)
    values[index] = first + index;
  return values;
}

// --- Tensor DMA descriptors ---

typedef int v4i __attribute__((ext_vector_type(4)));
typedef int v8i __attribute__((ext_vector_type(8)));

/// Descriptor groups 0 and 1 (CDNA5 ISA 10.11.4, Tables 62 and 63). Kernels take them
/// by value, so they arrive in SGPRs; groups 2 and 3 are NULL.
struct TensorDesc {
  v4i group0;
  v8i group1;
};

/// A one-row transfer of 4-byte elements between global memory and LDS.
struct Tile {
  const void *global = nullptr;
  uint32_t lds_offset = 0;
  uint32_t tensor_elements = kTileElements; ///< Elements past this are out of the tensor.
  uint32_t tile_elements = kTileElements;   ///< Zero makes the tile a NOP.
  uint32_t count = 1;                       ///< Zero makes this a NULL tensor.
  bool pad = false;
  uint32_t pad_interval = 0; ///< 2 << pad_interval dwords between pads.
  uint32_t pad_amount = 0;   ///< pad_amount + 1 dwords of padding.
};

TensorDesc describe(const Tile &tile) {
  uint32_t words[12] = {};
  const uint64_t address = reinterpret_cast<uint64_t>(tile.global);
  words[0] = tile.count;
  words[1] = tile.lds_offset;
  words[2] = static_cast<uint32_t>(address);
  words[3] = static_cast<uint32_t>((address >> 32) & 0x1ffffffu) | (2u << 30); // type 2.
  words[4] = (2u << 16) | (uint32_t{tile.pad} << 20) | (tile.pad_interval << 22) |
             (tile.pad_amount << 25);
  words[5] = (tile.tensor_elements & 0xffffu) << 16;    // tensor_dim0[15:0].
  words[6] = (tile.tensor_elements >> 16) | (1u << 16); // tensor_dim1 = 1.
  words[7] = (tile.tile_elements & 0xffffu) << 16;      // tile_dim0.
  words[8] = 1;                                         // tile_dim1.
  words[9] = kTileElements;                             // tensor_dim0_stride.
  TensorDesc desc;
  std::memcpy(&desc.group0, &words[0], sizeof(desc.group0));
  std::memcpy(&desc.group1, &words[4], sizeof(desc.group1));
  return desc;
}

// --- Device helpers. Every wait is explicit; nothing here lets the compiler
// --- add one. ---

/// This wave's index in the workgroup, as a scalar so branches on it are
/// uniform and the tensor instructions they guard issue once per wave.
__device__ inline int waveIndex() { return __builtin_amdgcn_readfirstlane(threadIdx.x) / kWave; }

__device__ inline int lane() { return threadIdx.x % kWave; }

__device__ inline void tensorLoad(const TensorDesc &desc) {
  asm volatile("tensor_load_to_lds %0, %1" ::"s"(desc.group0), "s"(desc.group1) : "memory");
}

__device__ inline void tensorStore(const TensorDesc &desc) {
  asm volatile("tensor_store_from_lds %0, %1" ::"s"(desc.group0), "s"(desc.group1) : "memory");
}

template <int Count> __device__ inline void waitTensorcnt() {
  asm volatile("s_wait_tensorcnt %0" ::"n"(Count) : "memory");
}

__device__ inline void waitDscnt() { asm volatile("s_wait_dscnt 0" ::: "memory"); }

/// A workgroup barrier with no implied waits, unlike __syncthreads().
__device__ inline void barrier() {
  asm volatile("s_barrier_signal -1\n"
               "s_barrier_wait -1" ::: "memory");
}

/// Arrive at the workgroup barrier without blocking (CDNA5 ISA 5.6).
__device__ inline void barrierSignal() { asm volatile("s_barrier_signal -1" ::: "memory"); }

/// Block until every wave of the workgroup has signalled or ended (CDNA5 ISA 5.6).
__device__ inline void barrierWait() { asm volatile("s_barrier_wait -1" ::: "memory"); }

/// Read an int from LDS and wait for it, so a case reports only the LDS race
/// it is about and never a race on the destination register.
__device__ inline int ldsReadAndWait(uint32_t byte_offset) {
  int value;
  asm volatile("ds_load_b32 %0, %1\n"
               "s_wait_dscnt 0"
               : "=v"(value)
               : "v"(byte_offset)
               : "memory");
  return value;
}

/// Read an int from LDS without waiting; wait with waitDscnt() before using it.
__device__ inline int ldsReadNoWait(uint32_t byte_offset) {
  int value;
  asm volatile("ds_load_b32 %0, %1" : "=v"(value) : "v"(byte_offset) : "memory");
  return value;
}

/// Issue one LDS write and return without waiting for it; wait with waitDscnt()
/// where the write must have completed.
__device__ inline void ldsWrite(uint32_t byte_offset, int value) {
  asm volatile("ds_store_b32 %0, %1" ::"v"(byte_offset), "v"(value) : "memory");
}

/// Copy `src[lane]` into the LDS int at `tile_offset + lane * 4` without
/// waiting; wait with waitAsynccnt().
__device__ inline void asyncLoadToLds(const int *src, uint32_t tile_offset) {
  asm volatile("global_load_async_to_lds_b32 %[lds], %[offset], %[base]"
               :
               : [lds] "v"(tile_offset + lane() * kElementBytes),
                 [offset] "v"(lane() * kElementBytes), [base] "s"(src)
               : "memory");
}

/// Copy the LDS int at `tile_offset + lane * 4` to `dst[lane]` without waiting;
/// wait with waitAsynccnt().
__device__ inline void asyncStoreFromLds(int *dst, uint32_t tile_offset) {
  asm volatile("global_store_async_from_lds_b32 %[offset], %[lds], %[base]"
               :
               : [offset] "v"(lane() * kElementBytes),
                 [lds] "v"(tile_offset + lane() * kElementBytes), [base] "s"(dst)
               : "memory");
}

template <int Count> __device__ inline void waitAsynccnt() {
  asm volatile("s_wait_asynccnt %0" ::"n"(Count) : "memory");
}

/// Fill one tile of LDS with `value` and wait for the writes.
__device__ inline void ldsFillAndWait(uint32_t byte_offset, int value) {
  ldsWrite(byte_offset + lane() * kElementBytes, value);
  waitDscnt();
}

static constexpr RaceExpectation kVgprLoadcntRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "global_load_b32",
    .consumer = "global_store_b32",
};

static constexpr RaceExpectation kTensorLoadThenReadRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "tensor_load_to_lds",
    .consumer = "ds_load_b32",
};

static constexpr RaceExpectation kReadThenTensorLoadRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "ds_load_b32",
    .consumer = "tensor_load_to_lds",
};

static constexpr RaceExpectation kTensorStoreThenWriteRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "tensor_store_from_lds",
    .consumer = "ds_store_b32",
};

static constexpr RaceExpectation kDsWriteThenTensorStoreRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "ds_store_b32",
    .consumer = "tensor_store_from_lds",
};

static constexpr RaceExpectation kTensorLoadThenTensorStoreRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "tensor_load_to_lds",
    .consumer = "tensor_store_from_lds",
};

static constexpr RaceExpectation kAsyncLoadThenTensorStoreRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "global_load_async_to_lds_b32",
    .consumer = "tensor_store_from_lds",
};

static constexpr RaceExpectation kTensorStoreThenTensorLoadRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "tensor_store_from_lds",
    .consumer = "tensor_load_to_lds",
};

static constexpr RaceExpectation kAsyncStoreThenWriteRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "global_store_async_from_lds_b32",
    .consumer = "ds_store_b32",
};

static constexpr RaceExpectation kAsyncStoreB128ThenWriteRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "global_store_async_from_lds_b128",
    .consumer = "ds_store_b32",
};

static constexpr RaceExpectation kAsyncStoreB8ThenByteWriteRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "global_store_async_from_lds_b8",
    .consumer = "ds_store_b8",
};

static constexpr RaceExpectation kDsWriteThenAsyncStoreRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "ds_store_b32",
    .consumer = "global_store_async_from_lds_b32",
};

static constexpr RaceExpectation kAsyncLoadThenAsyncStoreRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "global_load_async_to_lds_b32",
    .consumer = "global_store_async_from_lds_b32",
};

static constexpr RaceExpectation kAsyncStoreThenAsyncLoadRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "global_store_async_from_lds_b32",
    .consumer = "global_load_async_to_lds_b32",
};

static constexpr RaceExpectation kAsyncLoadThenReadRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "global_load_async_to_lds_b32",
    .consumer = "ds_load_b32",
};

static constexpr RaceExpectation kAsyncStoreThenTensorLoadRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "write",
    .producer = "global_store_async_from_lds_b32",
    .consumer = "tensor_load_to_lds",
};

static constexpr RaceExpectation kTensorLoadThenAsyncStoreRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .access = "read",
    .producer = "tensor_load_to_lds",
    .consumer = "global_store_async_from_lds_b32",
};

// --- GFX12 split wait counters ---

template <bool Wait> __global__ void vgpr_loadcnt_kernel(const int *src, int *dst) {
  int value;
  if (Wait)
    asm volatile("global_load_b32 %0, %1, off\n"
                 "s_wait_loadcnt 0"
                 : "=v"(value)
                 : "v"(&src[threadIdx.x]));
  else
    asm volatile("global_load_b32 %0, %1, off\n"
                 "s_nop 0"
                 : "=v"(value)
                 : "v"(&src[threadIdx.x]));
  dst[threadIdx.x] = value;
}

TEST_F(Gfx1250RaceTest, vgpr_loadcnt) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  vgpr_loadcnt_kernel<true><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, vgpr_loadcnt_race) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  vgpr_loadcnt_kernel<false><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kVgprLoadcntRaceExpectation);
}

// --- The issuing wave must wait for TENSORCNT, and only TENSORCNT ---

enum class WaitMode { Tensorcnt, None, OtherCounters };

template <WaitMode Mode> __global__ void tensor_load_same_wave_kernel(TensorDesc desc, int *dst) {
  tensorLoad(desc);
  if (Mode == WaitMode::Tensorcnt)
    waitTensorcnt<0>();
  if (Mode == WaitMode::OtherCounters)
    asm volatile("s_wait_loadcnt 0\n"
                 "s_wait_dscnt 0" ::: "memory");
  dst[threadIdx.x] = ldsReadAndWait(threadIdx.x * kElementBytes);
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_load_tensorcnt) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_same_wave_kernel<WaitMode::Tensorcnt>
      <<<1, kWave, kTileBytes>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, tensor_load_missing_tensorcnt_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_same_wave_kernel<WaitMode::None>
      <<<1, kWave, kTileBytes>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// LOADcnt and DScnt waits do not cover tensor DMA.
TEST_F(Gfx1250RaceTest, tensor_load_other_counters_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_same_wave_kernel<WaitMode::OtherCounters>
      <<<1, kWave, kTileBytes>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// --- Other waves need the issuing wave's wait and a barrier ---

enum class SyncMode { WaitAndBarrier, WaitOnly, BarrierOnly };

// Wave 0 loads the tile; wave 1 reads it.
template <SyncMode Mode>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
tensor_load_cross_wave_kernel(TensorDesc desc, int *dst) {
  const int wave = waveIndex();
  if (wave == 0) {
    tensorLoad(desc);
    if (Mode != SyncMode::BarrierOnly)
      waitTensorcnt<0>();
  }
  if (Mode != SyncMode::WaitOnly)
    barrier();
  if (wave == 1)
    dst[lane()] = ldsReadAndWait(lane() * kElementBytes);
  if (wave == 0)
    waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_load_cross_wave) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_cross_wave_kernel<SyncMode::WaitAndBarrier>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, tensor_load_cross_wave_no_barrier_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_cross_wave_kernel<SyncMode::WaitOnly>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Without a barrier the waves run in either order, so the race may be
  // reported in either direction.
  ExpectAnyRace({kTensorLoadThenReadRaceExpectation, kReadThenTensorLoadRaceExpectation});
}

// A barrier retires only transfers their wave has already waited for.
TEST_F(Gfx1250RaceTest, tensor_load_cross_wave_no_tensorcnt_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_cross_wave_kernel<SyncMode::BarrierOnly>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// --- Double-buffered pipeline ---

// Wave 0 loads two tiles, waits for all but the newest, and the workgroup
// synchronizes. The older tile is ready for wave 1; the newer one is not.
template <uint32_t ReadOffset>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
tensor_load_pipeline_kernel(TensorDesc older, TensorDesc newer, int *dst) {
  const int wave = waveIndex();
  if (wave == 0) {
    tensorLoad(older);
    tensorLoad(newer);
    waitTensorcnt<1>();
  }
  barrier();
  if (wave == 1)
    dst[lane()] = ldsReadAndWait(ReadOffset + lane() * kElementBytes);
  if (wave == 0)
    waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_load_pipeline_oldest) {
  auto *older = allocWithData<int>(kTileElements);
  auto *newer = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_pipeline_kernel<0><<<1, 2 * kWave, 2 * kTileBytes>>>(
      describe({.global = older}), describe({.global = newer, .lds_offset = kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, tensor_load_pipeline_newest_race) {
  auto *older = allocWithData<int>(kTileElements);
  auto *newer = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_pipeline_kernel<kTileBytes><<<1, 2 * kWave, 2 * kTileBytes>>>(
      describe({.global = older}), describe({.global = newer, .lds_offset = kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// Reading from the middle of the older tile, the first half of the lanes read
// its completed second half and the rest read the pending newer tile. Only
// those later lanes, at addresses in the newer tile, may be reported.
TEST_F(Gfx1250RaceTest, tensor_load_pipeline_straddling_race) {
  auto *older = allocWithData<int>(kTileElements);
  auto *newer = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_pipeline_kernel<kTileBytes / 2><<<1, 2 * kWave, 2 * kTileBytes>>>(
      describe({.global = older}), describe({.global = newer, .lds_offset = kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
  const auto parsed = rocjitsu::test::parseRaceLogFromEnvironment();
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  for (const auto &record : parsed.records) {
    EXPECT_EQ(record.wave, 1);
    EXPECT_GE(record.lane, kWave / 2);
    EXPECT_GE(record.reg, kTileBytes);
    EXPECT_LT(record.reg, kTileBytes + kTileBytes / 2);
  }
  // The lanes reading the completed tile get its second half.
  ExpectValues(dst, range(kTileElements / 2, kWave / 2));
}

// --- Iterations and disjoint ranges still belong to one tensor instruction ---

// One wave issues two tensor instructions, which fill three separate LDS rows:
//   multi:  copy the input row into A at byte 0 and B at byte 2 * kTileBytes.
//   single: copy the input row into C at byte 4 * kTileBytes.
// Each row occupies kTileBytes; the gaps between them remain untouched.
// Although multi performs two copies, it contributes only one TENSORcnt entry.
// Instructions complete in issue order, so waiting to one guarantees that the
// older instruction has finished, including every row it writes.
// MultiFirst chooses the issue order, WaitCount is the maximum outstanding count
// allowed by the wait, and Probe is the byte offset of the row to read afterward.
template <bool MultiFirst, int WaitCount, uint32_t Probe>
__global__ void tensor_iteration_count_kernel(TensorDesc multi, TensorDesc single, int *dst) {
  // Global increment zero copies the same input row. LDS advances by two rows.
  // The encoded iteration count in the last word's high half is 1 for two copies.
  const v4i iteration = {0, 2 * kTileElements, 0, 1 << 16};
  const v4i unused = {0, 0, 0, 0};
  if constexpr (!MultiFirst)
    tensorLoad(single);
  asm volatile("tensor_load_to_lds %0, %1, %2, %3"
               :: "s"(multi.group0), "s"(multi.group1), "s"(iteration), "s"(unused) : "memory");
  if constexpr (MultiFirst)
    tensorLoad(single);
  waitTensorcnt<WaitCount>();
  dst[lane()] = ldsReadAndWait(Probe + lane() * kElementBytes);
  waitTensorcnt<0>();
}

// multi -> single -> wait<=1 -> read B: safe.
// Completing the older multi instruction must make both A and B ready. Reading
// its second row checks that all iterations complete with the instruction.
TEST_F(Gfx1250RaceTest, tensor_iterations_oldest_all_ranges) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  auto multi = describe({.global = src});
  multi.group1[0] |= 1u << 19; // Enable the iteration descriptor.
  tensor_iteration_count_kernel<true, 1, 2 * kTileBytes>
      <<<1, kWave, 5 * kTileBytes>>>(
          multi, describe({.global = src, .lds_offset = 4 * kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

// multi -> single -> wait<=1 -> read C: race.
// The wait gives no completion guarantee for the younger single instruction.
TEST_F(Gfx1250RaceTest, tensor_iterations_newest_single_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  auto multi = describe({.global = src});
  multi.group1[0] |= 1u << 19; // Enable the iteration descriptor.
  tensor_iteration_count_kernel<true, 1, 4 * kTileBytes>
      <<<1, kWave, 5 * kTileBytes>>>(
          multi, describe({.global = src, .lds_offset = 4 * kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// single -> multi -> wait<=1 -> read A: race.
// The wait guarantees that single has completed, but even the first row of the
// younger multi instruction remains unprotected.
TEST_F(Gfx1250RaceTest, tensor_iterations_newest_first_range_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  auto multi = describe({.global = src});
  multi.group1[0] |= 1u << 19; // Enable the iteration descriptor.
  tensor_iteration_count_kernel<false, 1, 0>
      <<<1, kWave, 5 * kTileBytes>>>(
          multi, describe({.global = src, .lds_offset = 4 * kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// single -> multi -> wait<=1 -> read B: race.
// Likewise for the younger multi instruction's second row, so the detector must
// track every row of a pending iterated load, not only the first.
TEST_F(Gfx1250RaceTest, tensor_iterations_newest_second_range_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  auto multi = describe({.global = src});
  multi.group1[0] |= 1u << 19; // Enable the iteration descriptor.
  tensor_iteration_count_kernel<false, 1, 2 * kTileBytes>
      <<<1, kWave, 5 * kTileBytes>>>(
          multi, describe({.global = src, .lds_offset = 4 * kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// single -> multi -> wait<=2 -> read C: race.
// Only two instructions were issued, so this wait requires no progress at all.
// Incorrectly counting multi's copies separately would give three entries,
// causing the detector to retire single when waiting to two and miss this race.
TEST_F(Gfx1250RaceTest, tensor_iterations_do_not_add_counter_tokens_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  auto multi = describe({.global = src});
  multi.group1[0] |= 1u << 19; // Enable the iteration descriptor.
  tensor_iteration_count_kernel<false, 2, 4 * kTileBytes>
      <<<1, kWave, 5 * kTileBytes>>>(
          multi, describe({.global = src, .lds_offset = 4 * kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// --- A tensor store's LDS source ---

// Wave 0 stores the tile; wave 1 then overwrites it in LDS. The barrier orders
// the overwrite after the store issues. Without the wait, it does not retire
// the store, so the overwrite races with it.
template <bool Synchronized>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
tensor_store_source_overwrite_kernel(TensorDesc desc) {
  const int wave = waveIndex();
  if (wave == 0) {
    ldsFillAndWait(0, 100 + lane());
    tensorStore(desc);
    if (Synchronized)
      waitTensorcnt<0>();
  }
  barrier();
  if (wave == 1)
    ldsFillAndWait(0, -1);
  if (wave == 0)
    waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_store_source_overwrite) {
  auto *dst = alloc<int>(kTileElements);
  tensor_store_source_overwrite_kernel<true>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = dst}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100));
}

TEST_F(Gfx1250RaceTest, tensor_store_source_overwrite_race) {
  auto *dst = alloc<int>(kTileElements);
  tensor_store_source_overwrite_kernel<false>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = dst}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorStoreThenWriteRaceExpectation);
}

// DS writes and tensor DMA complete independently, so storing a tile the wave
// just wrote takes a DScnt wait first.
template <bool WaitDscnt> __global__ void tensor_store_after_ds_write_kernel(TensorDesc desc) {
  ldsWrite(lane() * kElementBytes, 100 + lane());
  if (WaitDscnt)
    waitDscnt();
  tensorStore(desc);
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_store_dscnt) {
  auto *dst = alloc<int>(kTileElements);
  tensor_store_after_ds_write_kernel<true><<<1, kWave, kTileBytes>>>(describe({.global = dst}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100));
}

TEST_F(Gfx1250RaceTest, tensor_store_missing_dscnt_race) {
  auto *dst = alloc<int>(kTileElements);
  tensor_store_after_ds_write_kernel<false><<<1, kWave, kTileBytes>>>(describe({.global = dst}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDsWriteThenTensorStoreRaceExpectation);
}

// The DS write and the tensor store share only one interior word: either a
// single DS-written word inside the full tile the store reads, or a one-word
// store inside the full tile the DS writes. Races are reported at that word.
constexpr int kInteriorElement = 13;
constexpr int kInteriorByte = kInteriorElement * kElementBytes;
constexpr int kInteriorValue = 500;

/// Expect every reported race to be at LDS byte `byte`.
void ExpectEveryRaceAtLdsByte(int byte) {
  const auto parsed = rocjitsu::test::parseRaceLogFromEnvironment();
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  for (const auto &record : parsed.records)
    EXPECT_EQ(record.reg, byte);
}

// The rest of the store's source is written and waited for first, so only the
// interior word's write can be pending.
template <bool WaitDscnt>
__global__ void tensor_store_after_interior_ds_write_kernel(TensorDesc desc) {
  ldsFillAndWait(0, 100 + lane());
  if (lane() == kInteriorElement)
    ldsWrite(kInteriorByte, kInteriorValue);
  if (WaitDscnt)
    waitDscnt();
  tensorStore(desc);
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_store_dscnt_interior_ds_write) {
  auto *dst = alloc<int>(kTileElements);
  tensor_store_after_interior_ds_write_kernel<true>
      <<<1, kWave, kTileBytes>>>(describe({.global = dst}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  std::vector<int> expected = range(100);
  expected[kInteriorElement] = kInteriorValue;
  ExpectValues(dst, expected);
}

TEST_F(Gfx1250RaceTest, tensor_store_missing_dscnt_interior_ds_write_race) {
  auto *dst = alloc<int>(kTileElements);
  tensor_store_after_interior_ds_write_kernel<false>
      <<<1, kWave, kTileBytes>>>(describe({.global = dst}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDsWriteThenTensorStoreRaceExpectation);
  ExpectEveryRaceAtLdsByte(kInteriorByte);
}

TEST_F(Gfx1250RaceTest, tensor_store_one_word_dscnt) {
  auto *dst = allocFilled(kTileElements, kUnwrittenValue);
  tensor_store_after_ds_write_kernel<true><<<1, kWave, kTileBytes>>>(
      describe({.global = dst, .lds_offset = kInteriorByte, .tile_elements = 1}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  std::vector<int> expected(kTileElements, kUnwrittenValue);
  expected[0] = 100 + kInteriorElement;
  ExpectValues(dst, expected);
}

TEST_F(Gfx1250RaceTest, tensor_store_one_word_missing_dscnt_race) {
  auto *dst = allocFilled(kTileElements, kUnwrittenValue);
  tensor_store_after_ds_write_kernel<false><<<1, kWave, kTileBytes>>>(
      describe({.global = dst, .lds_offset = kInteriorByte, .tile_elements = 1}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDsWriteThenTensorStoreRaceExpectation);
  ExpectEveryRaceAtLdsByte(kInteriorByte);
}

// An ordinary async load into LDS completes on ASYNCcnt, independently of
// tensor DMA, so a tensor store of the loaded tile needs s_wait_asynccnt first;
// s_wait_tensorcnt does not complete the load.
template <bool WaitForAsync>
__global__ void async_load_then_tensor_store_kernel(const int *src, TensorDesc store) {
  const uint32_t offset = lane() * kElementBytes;
  asm volatile("global_load_async_to_lds_b32 %[lds], %[offset], %[base]\n"
               :
               : [lds] "v"(offset), [offset] "v"(offset), [base] "s"(src)
               : "memory");
  if constexpr (WaitForAsync)
    asm volatile("s_wait_asynccnt 0" ::: "memory");
  else
    // Waiting for tensor DMA must not complete an ordinary async LDS load.
    waitTensorcnt<0>();
  tensorStore(store);
  waitTensorcnt<0>();
  asm volatile("s_wait_asynccnt 0" ::: "memory");
}

TEST_F(Gfx1250RaceTest, async_load_then_tensor_store) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements);
  async_load_then_tensor_store_kernel<true><<<1, kWave, kTileBytes>>>(
      src, describe({.global = stored}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(stored, range(0));
}

TEST_F(Gfx1250RaceTest, async_load_then_tensor_store_wrong_wait_race) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements);
  async_load_then_tensor_store_kernel<false><<<1, kWave, kTileBytes>>>(
      src, describe({.global = stored}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncLoadThenTensorStoreRaceExpectation);
}

// --- Same-wave tensor loads and stores over one tile need a TENSORcnt wait ---

// Tensor transfers from one wave complete on TENSORcnt in issue order (CDNA5 ISA
// 10.11.1), but that orders completion, not LDS access. A tensor load moves its
// data with async loads (10.11.3), and async loads and stores may access LDS out
// of order, even relative to each other (10.8). The detector therefore reports a
// tensor load and a tensor store from the same wave that touch the same bytes,
// in either order, until a TENSORcnt wait retires the earlier one.

// A load into a tile an earlier store is still reading may overwrite bytes the
// store has not read yet. The footprints are in dwords of a two-tile LDS
// allocation whose dword i starts as 100 + i; after both transfers the kernel
// reads back all of it.
struct SameWaveFootprint {
  int store_first;
  int store_count;
  int load_first;
  int load_count;
};

constexpr int kSameWaveLdsElements = 2 * kTileElements;

constexpr SameWaveFootprint kSameTile{
    .store_first = 0, .store_count = kTileElements, .load_first = 0, .load_count = kTileElements};
constexpr SameWaveFootprint kLoadInsideStore{
    .store_first = 0, .store_count = kTileElements, .load_first = 8, .load_count = 16};
constexpr SameWaveFootprint kStoreInsideLoad{
    .store_first = 8, .store_count = 16, .load_first = 0, .load_count = kTileElements};
constexpr SameWaveFootprint kLoadOverlapsStoreStart{
    .store_first = 16, .store_count = kTileElements, .load_first = 0, .load_count = kTileElements};
constexpr SameWaveFootprint kLoadOverlapsStoreEnd{
    .store_first = 0, .store_count = kTileElements, .load_first = 16, .load_count = kTileElements};

template <bool WaitTensorcnt>
__global__ void tensor_store_then_load_same_wave_kernel(TensorDesc store, TensorDesc load,
                                                        int *dst) {
  ldsFillAndWait(0, 100 + lane());
  ldsFillAndWait(kTileBytes, 100 + kWave + lane());
  tensorStore(store);
  if (WaitTensorcnt)
    waitTensorcnt<0>();
  tensorLoad(load);
  waitTensorcnt<0>();
  dst[lane()] = ldsReadAndWait(lane() * kElementBytes);
  dst[kWave + lane()] = ldsReadAndWait(kTileBytes + lane() * kElementBytes);
}

/// Launch the store-then-load kernel over `footprint`: the store copies LDS to
/// `stored`, the load copies `src` to LDS, and `dst` receives all of LDS.
template <bool WaitTensorcnt>
void launchStoreThenLoad(const SameWaveFootprint &footprint, int *stored, const int *src,
                         int *dst) {
  tensor_store_then_load_same_wave_kernel<WaitTensorcnt>
      <<<1, kWave, kSameWaveLdsElements * kElementBytes>>>(
          describe({.global = stored,
                    .lds_offset = static_cast<uint32_t>(footprint.store_first * kElementBytes),
                    .tile_elements = static_cast<uint32_t>(footprint.store_count)}),
          describe({.global = src,
                    .lds_offset = static_cast<uint32_t>(footprint.load_first * kElementBytes),
                    .tile_elements = static_cast<uint32_t>(footprint.load_count)}),
          dst);
  RACE_HIP_CHECK(hipGetLastError());
}

/// The LDS a synchronized store-then-load leaves: the initial values, with the
/// load's footprint replaced by `src`, which holds 0, 1, 2, ...
std::vector<int> expectedLdsAfterStoreThenLoad(const SameWaveFootprint &footprint) {
  std::vector<int> lds = range(100, kSameWaveLdsElements);
  for (int i = 0; i < footprint.load_count; ++i)
    lds[footprint.load_first + i] = i;
  return lds;
}

/// What a store-then-load writes to global memory: the store's footprint of the
/// initial LDS values.
std::vector<int> expectedStoreOutput(const SameWaveFootprint &footprint) {
  return range(100 + footprint.store_first, footprint.store_count);
}

/// The first LDS byte the store and the load share.
constexpr int firstSharedByte(const SameWaveFootprint &footprint) {
  return kElementBytes * std::max(footprint.store_first, footprint.load_first);
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave) {
  auto *stored = alloc<int>(kTileElements);
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<true>(kSameTile, stored, src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(stored, range(100));
  ExpectValues(dst, expectedLdsAfterStoreThenLoad(kSameTile));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_race) {
  auto *stored = alloc<int>(kTileElements);
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<false>(kSameTile, stored, src, dst);
  sync();
  ExpectRace(kTensorStoreThenTensorLoadRaceExpectation);
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_load_inside_store) {
  auto *stored = alloc<int>(kLoadInsideStore.store_count);
  auto *src = allocWithData<int>(kLoadInsideStore.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<true>(kLoadInsideStore, stored, src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(stored, expectedStoreOutput(kLoadInsideStore));
  ExpectValues(dst, expectedLdsAfterStoreThenLoad(kLoadInsideStore));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_load_inside_store_race) {
  auto *stored = alloc<int>(kLoadInsideStore.store_count);
  auto *src = allocWithData<int>(kLoadInsideStore.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<false>(kLoadInsideStore, stored, src, dst);
  sync();
  ExpectRace(kTensorStoreThenTensorLoadRaceExpectation);
  ExpectEveryRaceAtLdsByte(firstSharedByte(kLoadInsideStore));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_store_inside_load) {
  auto *stored = alloc<int>(kStoreInsideLoad.store_count);
  auto *src = allocWithData<int>(kStoreInsideLoad.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<true>(kStoreInsideLoad, stored, src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(stored, expectedStoreOutput(kStoreInsideLoad));
  ExpectValues(dst, expectedLdsAfterStoreThenLoad(kStoreInsideLoad));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_store_inside_load_race) {
  auto *stored = alloc<int>(kStoreInsideLoad.store_count);
  auto *src = allocWithData<int>(kStoreInsideLoad.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<false>(kStoreInsideLoad, stored, src, dst);
  sync();
  ExpectRace(kTensorStoreThenTensorLoadRaceExpectation);
  ExpectEveryRaceAtLdsByte(firstSharedByte(kStoreInsideLoad));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_load_overlaps_store_start) {
  auto *stored = alloc<int>(kLoadOverlapsStoreStart.store_count);
  auto *src = allocWithData<int>(kLoadOverlapsStoreStart.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<true>(kLoadOverlapsStoreStart, stored, src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(stored, expectedStoreOutput(kLoadOverlapsStoreStart));
  ExpectValues(dst, expectedLdsAfterStoreThenLoad(kLoadOverlapsStoreStart));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_load_overlaps_store_start_race) {
  auto *stored = alloc<int>(kLoadOverlapsStoreStart.store_count);
  auto *src = allocWithData<int>(kLoadOverlapsStoreStart.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<false>(kLoadOverlapsStoreStart, stored, src, dst);
  sync();
  ExpectRace(kTensorStoreThenTensorLoadRaceExpectation);
  ExpectEveryRaceAtLdsByte(firstSharedByte(kLoadOverlapsStoreStart));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_load_overlaps_store_end) {
  auto *stored = alloc<int>(kLoadOverlapsStoreEnd.store_count);
  auto *src = allocWithData<int>(kLoadOverlapsStoreEnd.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<true>(kLoadOverlapsStoreEnd, stored, src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(stored, expectedStoreOutput(kLoadOverlapsStoreEnd));
  ExpectValues(dst, expectedLdsAfterStoreThenLoad(kLoadOverlapsStoreEnd));
}

TEST_F(Gfx1250RaceTest, tensor_store_then_load_same_wave_load_overlaps_store_end_race) {
  auto *stored = alloc<int>(kLoadOverlapsStoreEnd.store_count);
  auto *src = allocWithData<int>(kLoadOverlapsStoreEnd.load_count);
  auto *dst = alloc<int>(kSameWaveLdsElements);
  launchStoreThenLoad<false>(kLoadOverlapsStoreEnd, stored, src, dst);
  sync();
  ExpectRace(kTensorStoreThenTensorLoadRaceExpectation);
  ExpectEveryRaceAtLdsByte(firstSharedByte(kLoadOverlapsStoreEnd));
}

// A store of the tile an earlier load is still writing may read bytes the load
// has not written yet.
template <bool WaitTensorcnt>
__global__ void tensor_load_then_store_same_wave_kernel(TensorDesc load, TensorDesc store) {
  tensorLoad(load);
  if (WaitTensorcnt)
    waitTensorcnt<0>();
  tensorStore(store);
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_load_then_store_same_wave) {
  auto *src = allocWithData<int>(kTileElements);
  auto *stored = allocFilled(kTileElements, kUnwrittenValue);
  tensor_load_then_store_same_wave_kernel<true><<<1, kWave, kTileBytes>>>(
      describe({.global = src}), describe({.global = stored}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  // The store copies the tile the load wrote.
  ExpectValues(stored, range(0));
}

TEST_F(Gfx1250RaceTest, tensor_load_then_store_same_wave_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *stored = allocFilled(kTileElements, kUnwrittenValue);
  tensor_load_then_store_same_wave_kernel<false><<<1, kWave, kTileBytes>>>(
      describe({.global = src}), describe({.global = stored}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenTensorStoreRaceExpectation);
}

// Tensor stores and loads from one wave share TENSORcnt and complete in issue
// order. After a store from tile 0 and then a load into tile 1, waiting until at
// most one is outstanding completes the store: overwriting its source is safe,
// but the load may still be pending, so reading its tile races.
template <bool ReadNewer>
__global__ void tensor_mixed_partial_wait_kernel(TensorDesc store, TensorDesc load, int *dst) {
  ldsFillAndWait(0, 100 + lane());
  tensorStore(store);
  tensorLoad(load);
  waitTensorcnt<1>();
  if constexpr (ReadNewer) {
    // The load can still be pending even though the older store is complete.
    dst[lane()] = ldsReadAndWait(kTileBytes + lane() * kElementBytes);
  } else {
    // Only the completed store read this tile; the younger load uses another.
    ldsFillAndWait(0, 200 + lane());
  }
  waitTensorcnt<0>();
  if constexpr (!ReadNewer)
    dst[lane()] = ldsReadAndWait(kTileBytes + lane() * kElementBytes);
}

TEST_F(Gfx1250RaceTest, tensor_mixed_partial_wait_oldest_store) {
  auto *stored = alloc<int>(kTileElements), *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kTileElements);
  tensor_mixed_partial_wait_kernel<false><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = stored}), describe({.global = src, .lds_offset = kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(stored, range(100));
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, tensor_mixed_partial_wait_newest_load_race) {
  auto *stored = alloc<int>(kTileElements), *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kTileElements);
  tensor_mixed_partial_wait_kernel<true><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = stored}), describe({.global = src, .lds_offset = kTileBytes}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
  ExpectValues(stored, range(100));
}

// --- Tensor instructions that move no data still count on TENSORCNT ---

// A real load, then an instruction that moves nothing, then a wait that lets
// one transfer remain outstanding: that one is the empty instruction, so the
// real load is complete. Pipelines turn a prefetch past the end of a tensor
// into such an instruction.
template <int WaitCount>
__global__ void tensor_load_then_empty_kernel(TensorDesc real, TensorDesc empty, int *loaded,
                                              int *untouched) {
  ldsFillAndWait(kTileBytes, kUnwrittenValue);
  tensorLoad(real);
  tensorLoad(empty);
  waitTensorcnt<WaitCount>();
  loaded[lane()] = ldsReadAndWait(lane() * kElementBytes);
  untouched[lane()] = ldsReadAndWait(kTileBytes + lane() * kElementBytes);
  waitTensorcnt<0>();
}

// count = 0: a NULL tensor (CDNA5 ISA 10.11.4, Table 62). That a NULL tensor takes a
// TENSORcnt slot is a rocjitsu assumption pending hardware validation; only
// under it does s_wait_tensorcnt 1 retire the real load.
TEST_F(Gfx1250RaceTest, tensor_load_null_tensor_counts) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *untouched = alloc<int>(kWave);
  tensor_load_then_empty_kernel<1><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}),
      describe({.global = src, .lds_offset = kTileBytes, .count = 0}), loaded, untouched);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(loaded, range(0));
  ExpectValues(untouched, std::vector<int>(kWave, kUnwrittenValue));
}

// Waiting for two leaves the real load pending whether or not the NULL tensor
// takes a slot.
TEST_F(Gfx1250RaceTest, tensor_load_null_tensor_uncounted_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *untouched = alloc<int>(kWave);
  tensor_load_then_empty_kernel<2><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}),
      describe({.global = src, .lds_offset = kTileBytes, .count = 0}), loaded, untouched);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// tile_dim0 = 0: a NOP tile (CDNA5 ISA 10.11.4, Table 63).
TEST_F(Gfx1250RaceTest, tensor_load_empty_tile_counts) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *untouched = alloc<int>(kWave);
  tensor_load_then_empty_kernel<1><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}),
      describe({.global = src, .lds_offset = kTileBytes, .tile_elements = 0}), loaded,
      untouched);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(loaded, range(0));
  ExpectValues(untouched, std::vector<int>(kWave, kUnwrittenValue));
}

// Empty gathers use the same counter slot as dense NOPs. The two shapes
// exercise zero valid rows and zero row width independently (CDNA5 ISA 10.11.4).
TensorDesc describeEmptyGather(const void *global, bool zero_width) {
  auto desc = describe({.global = global, .lds_offset = kTileBytes,
                        .tile_elements = zero_width ? 0u : uint32_t{kTileElements}});
  desc.group0[0] |= (1u << 30) | (1u << 31);
  desc.group1[4] = zero_width ? 2 : 0;
  return desc;
}

TEST_F(Gfx1250RaceTest, tensor_load_empty_gather_zero_indices_counts) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *untouched = alloc<int>(kWave);
  tensor_load_then_empty_kernel<1><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}), describeEmptyGather(src, false), loaded, untouched);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(loaded, range(0));
  ExpectValues(untouched, std::vector<int>(kWave, kUnwrittenValue));
}

TEST_F(Gfx1250RaceTest, tensor_load_empty_gather_zero_indices_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *untouched = alloc<int>(kWave);
  tensor_load_then_empty_kernel<2><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}), describeEmptyGather(src, false), loaded, untouched);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

TEST_F(Gfx1250RaceTest, tensor_load_empty_gather_zero_width_counts) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *untouched = alloc<int>(kWave);
  tensor_load_then_empty_kernel<1><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}), describeEmptyGather(src, true), loaded, untouched);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(loaded, range(0));
  ExpectValues(untouched, std::vector<int>(kWave, kUnwrittenValue));
}

TEST_F(Gfx1250RaceTest, tensor_load_empty_gather_zero_width_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *untouched = alloc<int>(kWave);
  tensor_load_then_empty_kernel<2><<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}), describeEmptyGather(src, true), loaded, untouched);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// A store whose tile lies wholly outside the tensor writes nothing to global
// memory, but still counts. It reads no LDS either, so overwriting its tile
// while it is still pending is safe.
__global__ void tensor_load_then_empty_store_kernel(TensorDesc real, TensorDesc empty,
                                                    int *loaded) {
  tensorLoad(real);
  tensorStore(empty);
  waitTensorcnt<1>();
  loaded[lane()] = ldsReadAndWait(lane() * kElementBytes);
  ldsFillAndWait(kTileBytes, 100 + lane());
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_store_outside_tensor_counts) {
  auto *src = allocWithData<int>(kTileElements);
  auto *untouched = allocFilled(kTileElements, kUnwrittenValue);
  auto *loaded = alloc<int>(kWave);
  tensor_load_then_empty_store_kernel<<<1, kWave, 2 * kTileBytes>>>(
      describe({.global = src}),
      describe({.global = untouched, .lds_offset = kTileBytes, .tensor_elements = 0}), loaded);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(loaded, range(0));
  ExpectValues(untouched, std::vector<int>(kTileElements, kUnwrittenValue));
}

// A real store between two stores wholly outside the tensor, all from one LDS
// tile, then a DS overwrite of that tile. Waiting until at most one transfer is
// outstanding leaves only the trailing empty store pending, so the overwrite is
// safe; at most two leaves the real store pending, so it races. The empty
// stores read no LDS, so their sharing the tile cannot race either. This does
// not show that the leading empty store counts; the load case above does.
template <int Remaining>
__global__ void tensor_store_between_empty_stores_kernel(TensorDesc first_empty, TensorDesc real,
                                                         TensorDesc last_empty) {
  ldsFillAndWait(0, 100 + lane());
  tensorStore(first_empty);
  tensorStore(real);
  tensorStore(last_empty);
  waitTensorcnt<Remaining>();
  ldsFillAndWait(0, -1);
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_store_between_empty_stores_counts) {
  auto *first_untouched = allocFilled(kTileElements, kUnwrittenValue);
  auto *stored = allocFilled(kTileElements, kUnwrittenValue);
  auto *last_untouched = allocFilled(kTileElements, kUnwrittenValue);
  tensor_store_between_empty_stores_kernel<1><<<1, kWave, kTileBytes>>>(
      describe({.global = first_untouched, .tensor_elements = 0}), describe({.global = stored}),
      describe({.global = last_untouched, .tensor_elements = 0}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(stored, range(100));
  ExpectValues(first_untouched, std::vector<int>(kTileElements, kUnwrittenValue));
  ExpectValues(last_untouched, std::vector<int>(kTileElements, kUnwrittenValue));
}

TEST_F(Gfx1250RaceTest, tensor_store_between_empty_stores_wait_two_race) {
  auto *first_untouched = allocFilled(kTileElements, kUnwrittenValue);
  auto *stored = allocFilled(kTileElements, kUnwrittenValue);
  auto *last_untouched = allocFilled(kTileElements, kUnwrittenValue);
  tensor_store_between_empty_stores_kernel<2><<<1, kWave, kTileBytes>>>(
      describe({.global = first_untouched, .tensor_elements = 0}), describe({.global = stored}),
      describe({.global = last_untouched, .tensor_elements = 0}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorStoreThenWriteRaceExpectation);
  // Raced values are unconstrained, but the empty stores still write nothing.
  ExpectValues(first_untouched, std::vector<int>(kTileElements, kUnwrittenValue));
  ExpectValues(last_untouched, std::vector<int>(kTileElements, kUnwrittenValue));
}

// --- A store must omit the holes between partially in-bounds tile rows ---

// A store reads only the tile elements inside the tensor. Here the tile is two
// 32-element rows over a tensor 16 elements wide, so the store reads LDS bytes
// [0, 64) and [128, 192) and skips [64, 128) and [192, 256). Writing into a
// skipped hole while the store is pending is safe; writing the bytes it reads
// races.

TensorDesc describeStoreWithHoles(void *global) {
  auto desc = describe({.global = global, .tensor_elements = 16, .tile_elements = 32});
  desc.group1[2] = 2u << 16; // tensor_dim1 = 2.
  desc.group1[4] = 2;        // tile_dim1 = 2.
  desc.group1[5] = 16;       // Contiguous 16-element global rows.
  return desc;
}

template <bool WriteHole>
__global__ void tensor_store_holes_kernel(TensorDesc store) {
  ldsFillAndWait(0, 100 + lane());
  ldsFillAndWait(kTileBytes, 200 + lane());
  tensorStore(store);
  if (lane() < 16)
    ldsWrite((WriteHole ? 64 : 0) + lane() * kElementBytes, 300 + lane());
  waitDscnt();
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_store_holes) {
  auto *stored = alloc<int>(kTileElements);
  tensor_store_holes_kernel<true><<<1, kWave, 2 * kTileBytes>>>(describeStoreWithHoles(stored));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  auto expected = range(100, 16);
  const auto second = range(200, 16);
  expected.insert(expected.end(), second.begin(), second.end());
  ExpectValues(stored, expected);
}

TEST_F(Gfx1250RaceTest, tensor_store_holes_adjacent_data_race) {
  auto *stored = alloc<int>(kTileElements);
  tensor_store_holes_kernel<false><<<1, kWave, 2 * kTileBytes>>>(describeStoreWithHoles(stored));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorStoreThenWriteRaceExpectation);
}

// --- Elements outside the tensor are zero-filled in LDS ---

constexpr uint32_t kTensorHalf = kTileElements / 2;

// The tile is twice as wide as the tensor; the second half reads as zero
// (CDNA5 ISA 10.11.6). Wave 1 reads only the zero-filled half, so a race found
// there cannot come from the copied half. The kUnwrittenValue fill is
// synchronized first, so it cannot race with that read. The second barrier
// orders the read after the load issues; without the wait, it does not retire
// the load, so the read races with it.
template <bool Synchronized>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
tensor_load_zero_fill_kernel(TensorDesc desc, int *dst) {
  const int wave = waveIndex();
  if (wave == 0)
    ldsFillAndWait(0, kUnwrittenValue);
  barrier();
  if (wave == 0) {
    tensorLoad(desc);
    if (Synchronized)
      waitTensorcnt<0>();
  }
  barrier();
  if (wave == 1)
    dst[lane()] = ldsReadAndWait((kTensorHalf + lane() % kTensorHalf) * kElementBytes);
  if (wave == 0)
    waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_load_zero_fill) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_zero_fill_kernel<true><<<1, 2 * kWave, kTileBytes>>>(
      describe({.global = src, .tensor_elements = kTensorHalf}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, std::vector<int>(kWave, 0));
}

TEST_F(Gfx1250RaceTest, tensor_load_zero_fill_cross_wave_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_zero_fill_kernel<false><<<1, 2 * kWave, kTileBytes>>>(
      describe({.global = src, .tensor_elements = kTensorHalf}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// The issuing wave, waiting for its load, reads the whole tile: the copied half
// then the zero-filled half. This keeps the value check that the cross-wave
// pair gives up by reading only zero-filled bytes. The tile starts as
// kUnwrittenValue, so a skipped zero-fill cannot pass for one.
__global__ void tensor_load_zero_fill_full_tile_kernel(TensorDesc desc, int *dst) {
  ldsFillAndWait(0, kUnwrittenValue);
  tensorLoad(desc);
  waitTensorcnt<0>();
  dst[lane()] = ldsReadAndWait(lane() * kElementBytes);
}

TEST_F(Gfx1250RaceTest, tensor_load_zero_fill_full_tile) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensor_load_zero_fill_full_tile_kernel<<<1, kWave, kTileBytes>>>(
      describe({.global = src, .tensor_elements = kTensorHalf}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  std::vector<int> expected = range(0, kTensorHalf);
  expected.resize(kTileElements, 0);
  ExpectValues(dst, expected);
}

// --- LDS padding is not written ---

// 16 dwords of data, then 4 dwords of padding, then the other 16.
constexpr uint32_t kPadOffset = 64;
constexpr uint32_t kPadBytes = 16;

// Wave 1 reads LDS at `ReadOffset` while wave 0's padded load is outstanding.
// The barrier orders the read after the load issues; with no wait before it, it
// does not retire the load.
template <uint32_t ReadOffset>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
tensor_load_padding_kernel(TensorDesc desc, int *loaded, int *concurrent) {
  const int wave = waveIndex();
  if (wave == 0)
    tensorLoad(desc);
  barrier();
  if (wave == 1)
    concurrent[lane()] = ldsReadAndWait(ReadOffset);
  if (wave == 0) {
    waitTensorcnt<0>();
    const uint32_t offset = lane() * kElementBytes + (lane() < 16 ? 0 : kPadBytes);
    loaded[lane()] = ldsReadAndWait(offset);
  }
}

TEST_F(Gfx1250RaceTest, tensor_load_padding_gap) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *concurrent = alloc<int>(kWave);
  tensor_load_padding_kernel<kPadOffset><<<1, 2 * kWave, kTileBytes + kPadBytes>>>(
      describe({.global = src, .pad = true, .pad_interval = 3, .pad_amount = 3}), loaded,
      concurrent);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(loaded, range(0));
}

TEST_F(Gfx1250RaceTest, tensor_load_padding_data_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *loaded = alloc<int>(kWave);
  auto *concurrent = alloc<int>(kWave);
  tensor_load_padding_kernel<kPadOffset + kPadBytes><<<1, 2 * kWave, kTileBytes + kPadBytes>>>(
      describe({.global = src, .pad = true, .pad_interval = 3, .pad_amount = 3}), loaded,
      concurrent);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// Three waves each load kStripeElements dwords per stripe, kStripesPerWave
// stripes, with padding that skips the other two waves' stripes, so together
// they fill 000011112222 repeated. Every load issues before the first barrier;
// each wave then waits for its own. Reading its own stripes is safe even while
// its peers' loads are pending, because their padded footprints are disjoint
// from its; a detector that tracked a padded load as one solid interval would
// report it. Reading the next wave's stripes instead races with that wave's
// pending load.
constexpr int kStripeWaves = 3;
constexpr int kStripeElements = 4;
constexpr int kStripesPerWave = 3;
constexpr int kStripeLoadElements = kStripeElements * kStripesPerWave;
constexpr int kStripedElements = kStripeLoadElements * kStripeWaves;

/// The LDS dword where `wave`'s load puts its element `lane`.
__device__ inline uint32_t stripeDword(int wave, int lane) {
  const int stripe = lane / kStripeElements;
  return (stripe * kStripeWaves + wave) * kStripeElements + lane % kStripeElements;
}

template <bool PeerStripes>
__global__ __attribute__((amdgpu_flat_work_group_size(kStripeWaves * kWave,
                                                     kStripeWaves * kWave))) void
tensor_load_interleaved_stripes_kernel(TensorDesc wave0, TensorDesc wave1, TensorDesc wave2,
                                       int *own, int *assembled) {
  const int wave = waveIndex();
  if (wave == 0)
    tensorLoad(wave0);
  else if (wave == 1)
    tensorLoad(wave1);
  else
    tensorLoad(wave2);
  barrier();
  waitTensorcnt<0>();
  const int read_wave = PeerStripes ? (wave + 1) % kStripeWaves : wave;
  if (lane() < kStripeLoadElements) {
    const uint32_t offset = stripeDword(read_wave, lane()) * kElementBytes;
    own[wave * kStripeLoadElements + lane()] = ldsReadAndWait(offset);
  }
  barrier();
  if (wave == 0) {
    assembled[lane()] = ldsReadAndWait(lane() * kElementBytes);
    if (lane() < kStripedElements - kWave)
      assembled[kWave + lane()] = ldsReadAndWait((kWave + lane()) * kElementBytes);
  }
}

/// Launch the interleaved-stripe kernel: wave w loads src[w * 12 .. w * 12 + 11].
template <bool PeerStripes>
void launchInterleavedStripes(const int *src, int *own, int *assembled) {
  auto stripes = [&](int wave) {
    return describe({.global = src + wave * kStripeLoadElements,
                     .lds_offset = static_cast<uint32_t>(wave * kStripeElements * kElementBytes),
                     .tile_elements = kStripeLoadElements,
                     .pad = true,
                     .pad_interval = 1, // A pad after every 4 dwords.
                     .pad_amount = 7}); // 8 dwords: the other two waves' stripes.
  };
  tensor_load_interleaved_stripes_kernel<PeerStripes>
      <<<1, kStripeWaves * kWave, 2 * kTileBytes>>>(stripes(0), stripes(1), stripes(2), own,
                                                    assembled);
  RACE_HIP_CHECK(hipGetLastError());
}

TEST_F(Gfx1250RaceTest, tensor_load_padding_interleaved_stripes) {
  auto *src = allocWithData<int>(kStripedElements);
  auto *own = alloc<int>(kStripedElements);
  auto *assembled = alloc<int>(kStripedElements);
  launchInterleavedStripes<false>(src, own, assembled);
  sync();
  ExpectNoRace();
  // Each wave read back exactly what it loaded.
  ExpectValues(own, range(0, kStripedElements));
  // LDS dword d holds element d % 4 of stripe d / 4, loaded by wave
  // (d / 4) % 3 as its stripe (d / 4) / 3.
  std::vector<int> expected(kStripedElements);
  for (int d = 0; d < kStripedElements; ++d) {
    const int stripe = d / kStripeElements;
    const int wave = stripe % kStripeWaves;
    expected[d] = wave * kStripeLoadElements + (stripe / kStripeWaves) * kStripeElements +
                  d % kStripeElements;
  }
  ExpectValues(assembled, expected);
}

TEST_F(Gfx1250RaceTest, tensor_load_padding_peer_stripe_race) {
  auto *src = allocWithData<int>(kStripedElements);
  auto *own = alloc<int>(kStripedElements);
  auto *assembled = alloc<int>(kStripedElements);
  launchInterleavedStripes<true>(src, own, assembled);
  sync();
  ExpectRace(kTensorLoadThenReadRaceExpectation);
}

// --- LDS addresses past the workgroup's allocation ---

// A 2048-byte allocation, one LDS block, with the tile's second half past it.
// The TDM keeps processing the whole descriptor past an out-of-range LDS
// address, so the in-range half transfers normally (CDNA5 ISA 10.11.6). With
// LDS_CONFIG.ADDR_OUT_OF_RANGE_REPORTING set, hardware also reports MEMVIOL to
// the wave once the descriptor completes; rocjitsu does not model that report.
// The ISA leaves the global values a store writes from out-of-range LDS
// undefined, so the store case checks only its in-range half.
constexpr int kLdsAllocation = 2048;
constexpr uint32_t kStraddlingOffset = kLdsAllocation - kTileBytes / 2;

__global__ void tensor_load_past_lds_allocation_kernel(TensorDesc desc, int *dst) {
  tensorLoad(desc);
  waitTensorcnt<0>();
  if (lane() < 16)
    dst[lane()] = ldsReadAndWait(kStraddlingOffset + lane() * kElementBytes);
}

TEST_F(Gfx1250RaceTest, tensor_load_past_lds_allocation) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = allocFilled(kTileElements / 2, kUnwrittenValue);
  tensor_load_past_lds_allocation_kernel<<<1, kWave, kLdsAllocation>>>(
      describe({.global = src, .lds_offset = kStraddlingOffset}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kTileElements / 2));
}

__global__ void tensor_store_past_lds_allocation_kernel(TensorDesc desc) {
  if (lane() < 16)
    ldsWrite(kStraddlingOffset + lane() * kElementBytes, 100 + lane());
  waitDscnt();
  tensorStore(desc);
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_store_past_lds_allocation) {
  auto *dst = alloc<int>(kTileElements);
  tensor_store_past_lds_allocation_kernel<<<1, kWave, kLdsAllocation>>>(
      describe({.global = dst, .lds_offset = kStraddlingOffset}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  // The CDNA5 ISA does not define the global values written from out-of-range LDS.
  std::vector<int> stored(kTileElements);
  RACE_HIP_CHECK(hipMemcpy(stored.data(), dst, kTileBytes, hipMemcpyDeviceToHost));
  stored.resize(kTileElements / 2);
  EXPECT_EQ(stored, range(100, kTileElements / 2));
}

// --- Async copies between global memory and LDS ---
//
// An async load writes LDS and an async store reads it, at a per-lane LDS
// address, until s_wait_asynccnt retires the copy (CDNA5 ISA 10.8). Async
// copies may access LDS out of order with each other (10.8), so a wave needs
// that wait before touching a copy's LDS bytes. The ISA does not specify their
// LDS order relative to DS instructions, so as a conservative rule rocjitsu
// also reports an async store that reads bytes of the same wave's pending DS
// write until s_wait_dscnt completes it. STOREcnt does not cover async stores.
// Loads complete in order with loads and stores with stores, but loads and
// stores complete out of order with each other (10.8).

/// The wait between an async store and the overwrite of its source.
enum class AsyncWait { Asynccnt, Storecnt, None };

/// Fill tile 0 with 100 + lane, store it with an async store, then overwrite
/// it. Only an ASYNCcnt wait between the store and the overwrite protects it.
template <AsyncWait Wait> __global__ void async_store_source_overwrite_kernel(int *dst) {
  ldsFillAndWait(0, 100 + lane());
  asyncStoreFromLds(dst, 0);
  if constexpr (Wait == AsyncWait::Asynccnt)
    waitAsynccnt<0>();
  else if constexpr (Wait == AsyncWait::Storecnt)
    // STOREcnt counts ordinary stores, not async stores.
    asm volatile("s_wait_storecnt 0" ::: "memory");
  ldsFillAndWait(0, -1);
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_source_overwrite) {
  auto *dst = alloc<int>(kTileElements);
  async_store_source_overwrite_kernel<AsyncWait::Asynccnt><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100));
}

TEST_F(Gfx1250RaceTest, async_store_source_overwrite_race) {
  auto *dst = alloc<int>(kTileElements);
  async_store_source_overwrite_kernel<AsyncWait::None><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

TEST_F(Gfx1250RaceTest, async_store_source_overwrite_storecnt_race) {
  auto *dst = alloc<int>(kTileElements);
  async_store_source_overwrite_kernel<AsyncWait::Storecnt><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

// Wave 0 stores the tile; wave 1 then overwrites it.
template <SyncMode Mode>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
async_store_cross_wave_kernel(int *dst) {
  const int wave = waveIndex();
  if (wave == 0) {
    ldsFillAndWait(0, 100 + lane());
    asyncStoreFromLds(dst, 0);
    if (Mode != SyncMode::BarrierOnly)
      waitAsynccnt<0>();
  }
  if (Mode != SyncMode::WaitOnly)
    barrier();
  if (wave == 1)
    ldsFillAndWait(0, -1);
  if (wave == 0)
    waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_cross_wave) {
  auto *dst = alloc<int>(kTileElements);
  async_store_cross_wave_kernel<SyncMode::WaitAndBarrier><<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100));
}

TEST_F(Gfx1250RaceTest, async_store_cross_wave_no_barrier_race) {
  auto *dst = alloc<int>(kTileElements);
  async_store_cross_wave_kernel<SyncMode::WaitOnly><<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Without a barrier the waves run in either order, so the race may be
  // reported in either direction.
  ExpectAnyRace(
      {kAsyncStoreThenWriteRaceExpectation, kDsWriteThenAsyncStoreRaceExpectation});
}

// A barrier retires only copies their wave has already waited for.
TEST_F(Gfx1250RaceTest, async_store_cross_wave_no_asynccnt_race) {
  auto *dst = alloc<int>(kTileElements);
  async_store_cross_wave_kernel<SyncMode::BarrierOnly><<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

// Wave 0 loads a tile with an async load; wave 1 then stores it out with an
// async store. Wave 1 may read the tile only after wave 0 waits and the
// workgroup passes a barrier.
template <SyncMode Mode>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
async_load_cross_wave_async_store_kernel(const int *src, int *dst) {
  const int wave = waveIndex();
  if (wave == 0) {
    asyncLoadToLds(src, 0);
    if (Mode != SyncMode::BarrierOnly)
      waitAsynccnt<0>();
  }
  if (Mode != SyncMode::WaitOnly)
    barrier();
  if (wave == 1)
    asyncStoreFromLds(dst, 0);
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_load_cross_wave_async_store) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  async_load_cross_wave_async_store_kernel<SyncMode::WaitAndBarrier>
      <<<1, 2 * kWave, kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, async_load_cross_wave_async_store_no_barrier_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  async_load_cross_wave_async_store_kernel<SyncMode::WaitOnly>
      <<<1, 2 * kWave, kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Without a barrier the waves run in either order, so the race may be
  // reported in either direction.
  ExpectAnyRace(
      {kAsyncLoadThenAsyncStoreRaceExpectation, kAsyncStoreThenAsyncLoadRaceExpectation});
}

TEST_F(Gfx1250RaceTest, async_load_cross_wave_async_store_no_asynccnt_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  async_load_cross_wave_async_store_kernel<SyncMode::BarrierOnly>
      <<<1, 2 * kWave, kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncLoadThenAsyncStoreRaceExpectation);
}

// Accesses that only read a tile do not race with each other, so after the
// tile is written and the workgroup synchronizes, wave 0's async store and wave
// 1's async store and DS read of it need no wait between them.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
async_store_shared_source_kernel(int *first, int *second, int *read) {
  const int wave = waveIndex();
  if (wave == 0)
    ldsFillAndWait(0, 100 + lane());
  barrier();
  if (wave == 0) {
    asyncStoreFromLds(first, 0);
  } else {
    asyncStoreFromLds(second, 0);
    read[lane()] = ldsReadAndWait(lane() * kElementBytes);
  }
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_shared_source) {
  auto *first = alloc<int>(kTileElements), *second = alloc<int>(kTileElements),
       *read = alloc<int>(kTileElements);
  async_store_shared_source_kernel<<<1, 2 * kWave, kTileBytes>>>(first, second, read);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(first, range(100));
  ExpectValues(second, range(100));
  ExpectValues(read, range(100));
}

// The ISA does not specify the LDS order of a DS write and a later async store
// of the same bytes, so as a conservative rule rocjitsu reports the store unless
// s_wait_dscnt completes the write first.
template <bool WaitForDs> __global__ void async_store_after_ds_write_kernel(int *dst) {
  ldsWrite(lane() * kElementBytes, 100 + lane());
  if constexpr (WaitForDs)
    waitDscnt();
  asyncStoreFromLds(dst, 0);
  waitAsynccnt<0>();
  waitDscnt();
}

TEST_F(Gfx1250RaceTest, async_store_dscnt) {
  auto *dst = alloc<int>(kTileElements);
  async_store_after_ds_write_kernel<true><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100));
}

TEST_F(Gfx1250RaceTest, async_store_missing_dscnt_race) {
  auto *dst = alloc<int>(kTileElements);
  async_store_after_ds_write_kernel<false><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDsWriteThenAsyncStoreRaceExpectation);
}

// Copy global -> LDS -> global in one wave. The two copies share ASYNCcnt but
// may access LDS out of order, so the store may read the tile before the load
// writes it unless an ASYNCcnt wait completes the load first. With only the
// load outstanding, waiting until at most one copy is outstanding does not.
template <int WaitCount>
__global__ void async_copy_load_then_store_kernel(const int *src, int *dst) {
  asyncLoadToLds(src, 0);
  waitAsynccnt<WaitCount>();
  asyncStoreFromLds(dst, 0);
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_copy_load_then_store) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  async_copy_load_then_store_kernel<0><<<1, kWave, kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, async_copy_load_then_store_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  async_copy_load_then_store_kernel<1><<<1, kWave, kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncLoadThenAsyncStoreRaceExpectation);
}

// Store a tile, then load new data into it: the load may overwrite bytes the
// store has not read yet.
template <bool Wait>
__global__ void async_copy_store_then_load_kernel(const int *src, int *stored, int *loaded) {
  ldsFillAndWait(0, 100 + lane());
  asyncStoreFromLds(stored, 0);
  if constexpr (Wait)
    waitAsynccnt<0>();
  asyncLoadToLds(src, 0);
  waitAsynccnt<0>();
  loaded[lane()] = ldsReadAndWait(lane() * kElementBytes);
}

TEST_F(Gfx1250RaceTest, async_copy_store_then_load) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements),
       *loaded = alloc<int>(kTileElements);
  async_copy_store_then_load_kernel<true><<<1, kWave, kTileBytes>>>(src, stored, loaded);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(stored, range(100));
  ExpectValues(loaded, range(0));
}

TEST_F(Gfx1250RaceTest, async_copy_store_then_load_race) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements),
       *loaded = alloc<int>(kTileElements);
  async_copy_store_then_load_kernel<false><<<1, kWave, kTileBytes>>>(src, stored, loaded);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenAsyncLoadRaceExpectation);
}

// Load tile 0, store tile 1, load tile 2, then wait until at most one copy is
// outstanding. Loads complete in order, so the first load has completed. Loads
// and stores complete out of order with each other, so either the store or the
// second load may be the one still pending.
enum class MixedProbe { ReadOldestLoad, OverwriteStore, ReadNewestLoad };

template <MixedProbe Probe>
__global__ void async_mixed_partial_wait_kernel(const int *src, int *stored, int *out) {
  ldsFillAndWait(kTileBytes, 100 + lane());
  asyncLoadToLds(src, 0);
  asyncStoreFromLds(stored, kTileBytes);
  asyncLoadToLds(src, 2 * kTileBytes);
  waitAsynccnt<1>();
  if constexpr (Probe == MixedProbe::ReadOldestLoad) {
    out[lane()] = ldsReadAndWait(lane() * kElementBytes);
  } else if constexpr (Probe == MixedProbe::OverwriteStore) {
    ldsFillAndWait(kTileBytes, -1);
  } else {
    out[lane()] = ldsReadAndWait(2 * kTileBytes + lane() * kElementBytes);
  }
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_mixed_partial_wait_oldest_load) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements),
       *out = alloc<int>(kTileElements);
  async_mixed_partial_wait_kernel<MixedProbe::ReadOldestLoad>
      <<<1, kWave, 3 * kTileBytes>>>(src, stored, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, range(0));
  ExpectValues(stored, range(100));
}

TEST_F(Gfx1250RaceTest, async_mixed_partial_wait_store_race) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements),
       *out = alloc<int>(kTileElements);
  async_mixed_partial_wait_kernel<MixedProbe::OverwriteStore>
      <<<1, kWave, 3 * kTileBytes>>>(src, stored, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

TEST_F(Gfx1250RaceTest, async_mixed_partial_wait_newest_load_race) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements),
       *out = alloc<int>(kTileElements);
  async_mixed_partial_wait_kernel<MixedProbe::ReadNewestLoad>
      <<<1, kWave, 3 * kTileBytes>>>(src, stored, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncLoadThenReadRaceExpectation);
}

// A double-buffered epilogue: each iteration fills one of two LDS tiles, stores
// it with an async store, then waits until at most WaitCount stores are
// outstanding before the next iteration refills the other tile. Stores complete
// in order with each other, so waiting for all but one completes the store of
// the tile the next iteration refills; waiting for all but two does not, and
// the third iteration overwrites the first store's pending source.
constexpr int kPipelineIterations = 4;

template <int WaitCount> __global__ void async_store_pipeline_kernel(int *dst) {
  for (int iteration = 0; iteration < kPipelineIterations; ++iteration) {
    const uint32_t tile = (iteration % 2) * kTileBytes;
    ldsFillAndWait(tile, 100 * (iteration + 1) + lane());
    asyncStoreFromLds(dst + iteration * kTileElements, tile);
    waitAsynccnt<WaitCount>();
  }
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_pipeline) {
  auto *dst = alloc<int>(kPipelineIterations * kTileElements);
  async_store_pipeline_kernel<1><<<1, kWave, 2 * kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  for (int iteration = 0; iteration < kPipelineIterations; ++iteration)
    ExpectValues(dst + iteration * kTileElements, range(100 * (iteration + 1)));
}

TEST_F(Gfx1250RaceTest, async_store_pipeline_wait_two_race) {
  auto *dst = alloc<int>(kPipelineIterations * kTileElements);
  async_store_pipeline_kernel<2><<<1, kWave, 2 * kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

// Async copies and tensor DMA complete on different counters, so a tensor load
// over a pending async store's source needs s_wait_asynccnt, and an async store
// of a pending tensor load's tile needs s_wait_tensorcnt.
template <bool WaitForAsync>
__global__ void async_store_then_tensor_load_kernel(int *stored, TensorDesc load) {
  ldsFillAndWait(0, 100 + lane());
  asyncStoreFromLds(stored, 0);
  if constexpr (WaitForAsync)
    waitAsynccnt<0>();
  else
    waitTensorcnt<0>();
  tensorLoad(load);
  waitTensorcnt<0>();
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_then_tensor_load) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements);
  async_store_then_tensor_load_kernel<true>
      <<<1, kWave, kTileBytes>>>(stored, describe({.global = src}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(stored, range(100));
}

TEST_F(Gfx1250RaceTest, async_store_then_tensor_load_wrong_wait_race) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements);
  async_store_then_tensor_load_kernel<false>
      <<<1, kWave, kTileBytes>>>(stored, describe({.global = src}));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenTensorLoadRaceExpectation);
}

template <bool WaitForTensor>
__global__ void tensor_load_then_async_store_kernel(TensorDesc load, int *stored) {
  tensorLoad(load);
  if constexpr (WaitForTensor)
    waitTensorcnt<0>();
  else
    waitAsynccnt<0>();
  asyncStoreFromLds(stored, 0);
  waitAsynccnt<0>();
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensor_load_then_async_store) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements);
  tensor_load_then_async_store_kernel<true>
      <<<1, kWave, kTileBytes>>>(describe({.global = src}), stored);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(stored, range(0));
}

TEST_F(Gfx1250RaceTest, tensor_load_then_async_store_wrong_wait_race) {
  auto *src = allocWithData<int>(kTileElements), *stored = alloc<int>(kTileElements);
  tensor_load_then_async_store_kernel<false>
      <<<1, kWave, kTileBytes>>>(describe({.global = src}), stored);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorLoadThenAsyncStoreRaceExpectation);
}

// Lane 0 stores 16 LDS bytes with one B128 store, then overwrites the int at
// `OverwriteOffset` without waiting. The store's last int, at byte 12, is part
// of its source; the int after it is not.
template <uint32_t OverwriteOffset> __global__ void async_store_b128_kernel(int *dst) {
  ldsFillAndWait(0, 100 + lane());
  if (lane() == 0) {
    asm volatile("global_store_async_from_lds_b128 %[offset], %[lds], %[base]"
                 :
                 : [offset] "v"(0), [lds] "v"(0), [base] "s"(dst)
                 : "memory");
    ldsWrite(OverwriteOffset, -1);
    waitDscnt();
  }
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_b128_next_int) {
  auto *dst = alloc<int>(4);
  async_store_b128_kernel<4 * kElementBytes><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, 4));
}

TEST_F(Gfx1250RaceTest, async_store_b128_last_int_race) {
  auto *dst = alloc<int>(4);
  async_store_b128_kernel<3 * kElementBytes><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreB128ThenWriteRaceExpectation);
}

// Lane 0 stores the one LDS byte at offset 5 with a B8 store, then overwrites
// LDS without waiting. Tile byte i holds i, so the store writes 5. Only byte 5
// is its source: overwriting both neighbours, bytes 4 and 6, is safe, which a
// detector tracking a wider read starting at byte 5 would report.
template <bool OverwriteSource> __global__ void async_store_b8_kernel(uint8_t *dst) {
  ldsFillAndWait(0, 0x03020100 + 0x04040404 * lane());
  if (lane() == 0) {
    if constexpr (OverwriteSource)
      asm volatile("global_store_async_from_lds_b8 %[offset], %[lds], %[base]\n"
                   "ds_store_b8 %[source], %[value]"
                   :
                   : [offset] "v"(0), [lds] "v"(5), [base] "s"(dst), [source] "v"(5),
                     [value] "v"(0xff)
                   : "memory");
    else
      asm volatile("global_store_async_from_lds_b8 %[offset], %[lds], %[base]\n"
                   "ds_store_b8 %[before], %[value]\n"
                   "ds_store_b8 %[after], %[value]"
                   :
                   : [offset] "v"(0), [lds] "v"(5), [base] "s"(dst), [before] "v"(4),
                     [after] "v"(6), [value] "v"(0xff)
                   : "memory");
    waitDscnt();
  }
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_b8_neighbor_byte) {
  auto *dst = alloc<uint8_t>(1);
  async_store_b8_kernel<false><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, std::vector<uint8_t>{5});
}

TEST_F(Gfx1250RaceTest, async_store_b8_source_byte_race) {
  auto *dst = alloc<uint8_t>(1);
  async_store_b8_kernel<true><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreB8ThenByteWriteRaceExpectation);
}

// IOFFSET applies to both addresses (CDNA5 ISA 10.8.1): with an offset of one
// tile, the store reads tile 1 and writes dst[kTileElements + lane]. Tile 0 is
// not part of its source.
template <uint32_t OverwriteOffset> __global__ void async_store_ioffset_kernel(int *dst) {
  ldsFillAndWait(0, 100 + lane());
  ldsFillAndWait(kTileBytes, 200 + lane());
  asm volatile("global_store_async_from_lds_b32 %[offset], %[lds], %[base] offset:%[ioffset]"
               :
               : [offset] "v"(lane() * kElementBytes), [lds] "v"(lane() * kElementBytes),
                 [base] "s"(dst), [ioffset] "n"(kTileBytes)
               : "memory");
  ldsFillAndWait(OverwriteOffset, -1);
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_ioffset_unoffset_tile) {
  auto *dst = alloc<int>(2 * kTileElements);
  async_store_ioffset_kernel<0><<<1, kWave, 2 * kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst + kTileElements, range(200));
}

TEST_F(Gfx1250RaceTest, async_store_ioffset_source_race) {
  auto *dst = alloc<int>(2 * kTileElements);
  async_store_ioffset_kernel<kTileBytes><<<1, kWave, 2 * kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

// Only odd lanes store. Without a wait, overwriting an even lane's int is safe,
// since no store reads it; overwriting an odd lane's int races.
template <int OverwriteParity> __global__ void async_store_partial_exec_kernel(int *dst) {
  ldsFillAndWait(0, 100 + lane());
  if (lane() & 1)
    asyncStoreFromLds(dst, 0);
  if ((lane() & 1) == OverwriteParity)
    ldsWrite(lane() * kElementBytes, -1);
  waitDscnt();
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_partial_exec_inactive_lanes) {
  auto *dst = allocFilled(kTileElements, kUnwrittenValue);
  async_store_partial_exec_kernel<0><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  std::vector<int> expected(kTileElements, kUnwrittenValue);
  for (int index = 1; index < kTileElements; index += 2)
    expected[index] = 100 + index;
  ExpectValues(dst, expected);
}

TEST_F(Gfx1250RaceTest, async_store_partial_exec_active_lane_race) {
  auto *dst = allocFilled(kTileElements, kUnwrittenValue);
  async_store_partial_exec_kernel<1><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

// The store's tile straddles the end of the LDS allocation: lanes 0-15 read
// inside it and lanes 16-31 past it. Lanes past it read no LDS bytes, so
// overwriting low LDS addresses while the store is pending is not a race. The
// overwrite never touches the in-range lanes' source, so this guards only
// against lanes past the allocation being tracked at a low LDS address.
__global__ void async_store_past_lds_allocation_kernel(int *dst) {
  if (lane() < 16)
    ldsWrite(kStraddlingOffset + lane() * kElementBytes, 100 + lane());
  waitDscnt();
  asyncStoreFromLds(dst, kStraddlingOffset);
  if (lane() >= 16)
    ldsWrite((lane() - 16) * kElementBytes, -1);
  waitDscnt();
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_past_lds_allocation) {
  auto *dst = alloc<int>(kTileElements);
  async_store_past_lds_allocation_kernel<<<1, kWave, kLdsAllocation>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  // CDNA5 ISA 3.3.3 specifies out-of-range LDS behavior for async loads only,
  // so the case checks only the in-range half.
  std::vector<int> stored(kTileElements);
  RACE_HIP_CHECK(hipMemcpy(stored.data(), dst, kTileBytes, hipMemcpyDeviceToHost));
  stored.resize(kTileElements / 2);
  EXPECT_EQ(stored, range(100, kTileElements / 2));
}

// Lane 0's B128 store starts two ints before the end of the LDS allocation, so
// its source is those two ints, and overwriting the second before the ASYNCcnt
// wait races.
constexpr uint32_t kB128StraddlingOffset = kLdsAllocation - 2 * kElementBytes;

template <bool Wait> __global__ void async_store_b128_past_lds_allocation_kernel(int *dst) {
  if (lane() < 2)
    ldsWrite(kB128StraddlingOffset + lane() * kElementBytes, 100 + lane());
  waitDscnt();
  if (lane() == 0) {
    asm volatile("global_store_async_from_lds_b128 %[offset], %[lds], %[base]"
                 :
                 : [offset] "v"(0), [lds] "v"(kB128StraddlingOffset), [base] "s"(dst)
                 : "memory");
    if constexpr (Wait)
      waitAsynccnt<0>();
    ldsWrite(kB128StraddlingOffset + kElementBytes, -1);
    waitDscnt();
  }
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_b128_past_lds_allocation) {
  auto *dst = alloc<int>(4);
  async_store_b128_past_lds_allocation_kernel<true><<<1, kWave, kLdsAllocation>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  // Only the in-range half is checked, as above.
  ExpectValues(dst, range(100, 2));
}

TEST_F(Gfx1250RaceTest, async_store_b128_past_lds_allocation_in_range_int_race) {
  auto *dst = alloc<int>(4);
  async_store_b128_past_lds_allocation_kernel<false><<<1, kWave, kLdsAllocation>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreB128ThenWriteRaceExpectation);
}

// Store tile 0, then issue a store of tile 1 with EXEC zero, then wait until at
// most one is outstanding. The EXEC-zero store moves no data, but with another
// async copy pending it still issues and takes an ASYNCcnt slot, so the wait
// completes the tile 0 store. Its lanes read nothing, so reusing tile 1 while it
// may still be pending is safe.
template <int WaitCount>
__global__ void async_store_exec_zero_kernel(int *first, int *second) {
  ldsFillAndWait(0, 100 + lane());
  ldsFillAndWait(kTileBytes, 200 + lane());
  asyncStoreFromLds(first, 0);
  uint32_t saved_exec;
  asm volatile("s_mov_b32 %[saved], exec_lo\n"
               "s_mov_b32 exec_lo, 0\n"
               "global_store_async_from_lds_b32 %[offset], %[lds], %[base]\n"
               "s_mov_b32 exec_lo, %[saved]"
               : [saved] "=&s"(saved_exec)
               : [offset] "v"(lane() * kElementBytes),
                 [lds] "v"(kTileBytes + lane() * kElementBytes), [base] "s"(second)
               : "memory");
  waitAsynccnt<WaitCount>();
  ldsFillAndWait(0, -1);
  ldsFillAndWait(kTileBytes, -2);
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, async_store_exec_zero_counts) {
  auto *first = alloc<int>(kTileElements);
  auto *second = allocFilled(kTileElements, kUnwrittenValue);
  async_store_exec_zero_kernel<1><<<1, kWave, 2 * kTileBytes>>>(first, second);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(first, range(100));
  ExpectValues(second, std::vector<int>(kTileElements, kUnwrittenValue));
}

TEST_F(Gfx1250RaceTest, async_store_exec_zero_wait_two_race) {
  auto *first = alloc<int>(kTileElements);
  auto *second = allocFilled(kTileElements, kUnwrittenValue);
  async_store_exec_zero_kernel<2><<<1, kWave, 2 * kTileBytes>>>(first, second);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

// --- Compiler-generated tensor load ---

// The builtin issues the load; the compiler emits no s_wait_tensorcnt for it,
// so the kernel adds one, and schedules the LDS accesses and their waits.
__global__ void tensor_load_builtin_kernel(TensorDesc desc, int *dst) {
  __shared__ int tile[kTileElements];
  tile[threadIdx.x] = kUnwrittenValue;
  __syncthreads();
  const v4i zero4 = {0, 0, 0, 0};
  const v8i zero8 = {0, 0, 0, 0, 0, 0, 0, 0};
  __builtin_amdgcn_tensor_load_to_lds(desc.group0, desc.group1, zero4, zero4, zero8, 0);
  waitTensorcnt<0>();
  dst[threadIdx.x] = tile[threadIdx.x];
}

TEST_F(Gfx1250RaceTest, tensor_load_builtin) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  // `tile` is the kernel's only LDS allocation, so it starts at offset 0.
  tensor_load_builtin_kernel<<<1, kWave>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

// --- Compiler-generated async copies ---
//
// The race cases in this section check the compiler's current behavior, not
// the ISA: they race only because the compiler emits no s_wait_asynccnt for the
// async copy builtins. A compiler that adds those waits makes them race-free,
// and they must then be updated.

// The compiler emits no s_wait_asynccnt for the async copy builtins, not even
// between a load and a store of the same LDS bytes, so the kernel adds it.
template <bool Wait> __global__ void async_copy_builtin_kernel(int *src, int *dst) {
  __shared__ int tile[kTileElements];
  __builtin_amdgcn_global_load_async_to_lds_b32(src + threadIdx.x, tile + threadIdx.x, 0, 0);
  if constexpr (Wait)
    __builtin_amdgcn_s_wait_asynccnt(0);
  __builtin_amdgcn_global_store_async_from_lds_b32(dst + threadIdx.x, tile + threadIdx.x, 0, 0);
  __builtin_amdgcn_s_wait_asynccnt(0);
}

TEST_F(Gfx1250RaceTest, async_copy_builtin) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  async_copy_builtin_kernel<true><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, async_copy_builtin_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(kTileElements);
  async_copy_builtin_kernel<false><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncLoadThenAsyncStoreRaceExpectation);
}

// __syncthreads() emits a barrier but no s_wait_asynccnt, so wave 0's async
// store is still reading its source when wave 1 overwrites it.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
async_store_syncthreads_kernel(int *dst) {
  __shared__ int tile[kTileElements];
  if (threadIdx.x < kWave) {
    tile[threadIdx.x] = 100 + threadIdx.x;
    waitDscnt(); // There is no DScnt wait builtin.
    __builtin_amdgcn_global_store_async_from_lds_b32(dst + threadIdx.x, tile + threadIdx.x, 0,
                                                     0);
  }
  __syncthreads();
  if (threadIdx.x >= kWave)
    tile[threadIdx.x - kWave] = -1;
  __builtin_amdgcn_s_wait_asynccnt(0);
}

TEST_F(Gfx1250RaceTest, async_store_syncthreads_race) {
  auto *dst = alloc<int>(kTileElements);
  async_store_syncthreads_kernel<<<1, 2 * kWave>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsyncStoreThenWriteRaceExpectation);
}

/// Observe that only this wave remains in a two-wave workgroup, without
/// signaling a barrier or ordering LDS accesses. CDNA5 S_GET_BARRIER_STATE
/// reports the member count in bits 10:4; its result requires a KMCNT wait.
__device__ inline void waitForWriterExit() {
  uint32_t state;
  do {
    asm volatile("s_get_barrier_state %0, -1\n"
                 "s_wait_kmcnt 0"
                 : "=s"(state)
                 :
                 : "memory");
  } while (((state >> 4) & 0x7fu) != 1);
}

// A named barrier joined only by the reader does not order the writer's LDS
// accesses, even if the writer has already ended.
// Adding a workgroup barrier supplies the missing ordering.
template <bool WorkgroupAfter>
__attribute__((amdgpu_flat_work_group_size(64, 64)))
__global__ void named_barrier_exited_writer_kernel(int *out) {
  __shared__ int tile[2 * kWave];
  __shared__ __amdgpu_named_workgroup_barrier_t named;
  const uint32_t address =
      static_cast<uint32_t>(reinterpret_cast<uintptr_t>(&tile[threadIdx.x]));
  barrier();
  if (waveIndex() == 1) {
    ldsWrite(address, threadIdx.x + 11);
    waitDscnt();
    return;
  }
  waitForWriterExit();
  // Use the barrier type and builtins so the compiler reserves a named barrier
  // in the kernel descriptor and selects its ID.
  __builtin_amdgcn_s_barrier_init(&named, 1);
  __builtin_amdgcn_s_barrier_join(&named);
  __builtin_amdgcn_s_barrier_signal_var(&named, 0);
  asm volatile("s_barrier_wait 0" ::: "memory");
  if constexpr (WorkgroupAfter)
    barrier();
  out[threadIdx.x] = ldsReadAndWait(address + kTileBytes);
}

TEST_F(Gfx1250RaceTest, named_barrier_exited_writer_race) {
  named_barrier_exited_writer_kernel<false><<<1, 2 * kWave>>>(alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace({.kernel = "named_barrier_exited_writer_kernel",
              .type = "LDS",
              .access = "read",
              .wave = 0,
              .lane = 0,
              .producer = "ds_store_b32",
              .consumer = "ds_load_b32"});
}

TEST_F(Gfx1250RaceTest, named_then_workgroup_barrier_exited_writer) {
  int *out = alloc<int>(kWave);
  named_barrier_exited_writer_kernel<true><<<1, 2 * kWave>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectValues(out, range(kWave + 11));
  ExpectNoRace();
}

// The reader's cluster barrier does not order the writer's LDS accesses,
// even if the writer has already ended. A workgroup barrier supplies the ordering.
template <bool WorkgroupAfter>
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(64, 64)))
__global__ void cluster_barrier_exited_writer_kernel(int *out) {
  __shared__ int tile[2 * kWave];
  const uint32_t address =
      static_cast<uint32_t>(reinterpret_cast<uintptr_t>(&tile[threadIdx.x]));
  barrier();
  if (waveIndex() == 1) {
    // Only workgroup 0 accesses LDS; workgroup 1 supplies the other cluster
    // signal. One surviving race cannot hide incorrect retirement in a peer.
    if (blockIdx.x == 0) {
      ldsWrite(address, threadIdx.x + 11);
      waitDscnt();
    }
    return;
  }
  waitForWriterExit();
  asm volatile("s_barrier_signal -3\n"
               "s_barrier_wait -3" ::: "memory");
  if constexpr (WorkgroupAfter)
    barrier();
  if (blockIdx.x == 0)
    out[threadIdx.x] = ldsReadAndWait(address + kTileBytes);
}

/// Launch `kernel` as one cluster of two workgroups of two waves. Both
/// workgroups run the same code in one dispatch, and the race plugin reports
/// a race once per dispatch for the instructions involved, so a race that
/// each workgroup has is reported once.
/// The arguments convert to the kernel's parameter types.
template <typename... Args>
void launchCluster(void (*kernel)(Args...), std::type_identity_t<Args>... args) {
  hipLaunchAttribute cluster{};
  cluster.id = hipLaunchAttributeClusterDimension;
  cluster.value.clusterDim = {2, 1, 1};
  hipLaunchConfig_t config{};
  config.gridDim = dim3(2);
  config.blockDim = dim3(2 * kWave);
  config.attrs = &cluster;
  config.numAttrs = 1;
  RACE_HIP_CHECK(hipLaunchKernelEx(&config, kernel, args...));
}

template <bool WorkgroupAfter> void launchClusterExitedWriter(int *out) {
  launchCluster(cluster_barrier_exited_writer_kernel<WorkgroupAfter>, out);
}

TEST_F(Gfx1250RaceTest, cluster_barrier_exited_writer_race) {
  launchClusterExitedWriter<false>(alloc<int>(kWave));
  sync();
  ExpectRace({.kernel = "cluster_barrier_exited_writer_kernel",
              .type = "LDS",
              .access = "read",
              .wave = 0,
              .lane = 0,
              .producer = "ds_store_b32",
              .consumer = "ds_load_b32"});
}

TEST_F(Gfx1250RaceTest, cluster_then_workgroup_barrier_exited_writer) {
  int *out = alloc<int>(kWave);
  launchClusterExitedWriter<true>(out);
  sync();
  ExpectValues(out, range(kWave + 11));
  ExpectNoRace();
}

// --- Counter-capacity backpressure ---

// Each memory counter is finite, and issuing an instruction that would overflow
// one stalls the wave until the oldest operation completes (CDNA5 ISA 5.7.1).
// For a counter whose operations complete in issue order, that proves the
// oldest one complete without an explicit wait. Each case issues an oldest
// operation, then enough younger operations on the same counter to fill it
// (clean) or to stop one short (race), and uses the oldest result with no wait.
// Cases named for what does not happen (`*_does_not_*` and `*_do_not_*`) have
// no clean partner: each shows that a full counter of one kind, or completions
// of one type, prove nothing about an operation on another.

// LOADcnt, STOREcnt, DScnt, ASYNCcnt and TENSORcnt are 6-bit counters and KMcnt
// is a 5-bit counter (the counter table in CDNA5 ISA 5.7.1). Issue stalls
// rather than overflow a counter, so each holds 2^n - 1 tokens.
constexpr int kCounterCapacity = 63; // 2^6 - 1.
constexpr int kKmcntCapacity = 31;   // 2^5 - 1.

// Younger loads write VGPRs v64 onward, one register each, so no two pending
// loads share a destination. That keeps the clean cases independent of
// whether same-type loads write their VGPRs in order (CDNA5 ISA 5.7.1 allows
// out-of-order writeback).
#define RACE_YOUNGER_VGPR_CLOBBERS \
  "v64", "v65", "v66", "v67", "v68", "v69", "v70", "v71", "v72", "v73", \
  "v74", "v75", "v76", "v77", "v78", "v79", "v80", "v81", "v82", "v83", \
  "v84", "v85", "v86", "v87", "v88", "v89", "v90", "v91", "v92", "v93", \
  "v94", "v95", "v96", "v97", "v98", "v99", "v100", "v101", "v102", "v103", \
  "v104", "v105", "v106", "v107", "v108", "v109", "v110", "v111", "v112", "v113", \
  "v114", "v115", "v116", "v117", "v118", "v119", "v120", "v121", "v122", "v123", \
  "v124", "v125", "v126"
// Younger scalar loads write s40 onward, one register each.
#define RACE_YOUNGER_SGPR_CLOBBERS \
  "s40", "s41", "s42", "s43", "s44", "s45", "s46", "s47", "s48", "s49", \
  "s50", "s51", "s52", "s53", "s54", "s55", "s56", "s57", "s58", "s59", \
  "s60", "s61", "s62", "s63", "s64", "s65", "s66", "s67", "s68", "s69", \
  "s70"

static constexpr RaceExpectation kLoadcntCapacityRaceExpectation{
    .findings = FindingCount::One,
    .type = "VGPR",
    .producer = "global_load_b32",
    .consumer = "v_mov_b32",
};

static constexpr RaceExpectation kDscntCapacityRaceExpectation{
    .findings = FindingCount::One,
    .type = "VGPR",
    .producer = "ds_load_b32",
    .consumer = "v_mov_b32",
};

static constexpr RaceExpectation kKmcntCapacityRaceExpectation{
    .findings = FindingCount::One,
    .type = "SGPR",
    .producer = "s_load_b32",
    .consumer = "v_mov_b32",
};

static constexpr RaceExpectation kAsynccntCapacityRaceExpectation{
    .findings = FindingCount::One,
    .type = "LDS",
    .access = "read",
    .producer = "global_load_async_to_lds_b32",
    .consumer = "ds_load_b32",
};

static constexpr RaceExpectation kTensorcntCapacityRaceExpectation{
    .findings = FindingCount::One,
    .type = "LDS",
    .access = "read",
    .producer = "tensor_load_to_lds",
    .consumer = "ds_load_b32",
};

static constexpr RaceExpectation kDsWriteThenReadRaceExpectation{
    .findings = FindingCount::One,
    .type = "LDS",
    .access = "read",
    .producer = "ds_store_b32",
    .consumer = "ds_load_b32",
};

// A load, `Younger` younger loads, then a use of the oldest load's result. With
// `ExecZeroBeforeLast`, the second-to-last younger load runs with EXEC zero and
// the last one is active. The EXEC-zero load still holds a LOADcnt slot,
// because VMEM is skipped only when EXEC is zero and LOADcnt, STOREcnt,
// ASYNCcnt and TENSORcnt are all zero (CDNA5 ISA 3.2.2.1). So it is the last,
// active load's issue that finds the counter full, and only if the EXEC-zero
// load's slot is counted.
template <int Younger, bool ExecZeroBeforeLast = false>
__global__ void loadcnt_capacity_kernel(const int *src, int *dst) {
  static_assert(Younger <= kCounterCapacity);
  constexpr int kUnmaskedYounger = ExecZeroBeforeLast ? Younger - 2 : Younger;
  int producer, result, saved_exec;
  asm volatile("global_load_b32 %[producer], %[address], off\n"
               ".set race_vgpr, 64\n"
               ".rept %c[unmasked]\n"
               "global_load_b32 v[race_vgpr], %[address], off\n"
               ".set race_vgpr, race_vgpr + 1\n"
               ".endr\n"
               ".if %c[exec_zero]\n"
               "s_mov_b32 %[saved_exec], exec_lo\n"
               "s_mov_b32 exec_lo, 0\n"
               "global_load_b32 v[race_vgpr], %[address], off\n"
               "s_mov_b32 exec_lo, %[saved_exec]\n"
               ".set race_vgpr, race_vgpr + 1\n"
               "global_load_b32 v[race_vgpr], %[address], off\n"
               ".endif\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [result] "=&v"(result),
                 [saved_exec] "=&s"(saved_exec)
               : [address] "v"(&src[threadIdx.x]), [unmasked] "n"(kUnmaskedYounger),
                 [exec_zero] "n"(ExecZeroBeforeLast ? 1 : 0)
               : "memory", RACE_YOUNGER_VGPR_CLOBBERS);
  asm volatile("s_wait_loadcnt 0" ::: "memory");
  dst[threadIdx.x] = result;
}

TEST_F(Gfx1250RaceTest, loadcnt_capacity_boundary) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  loadcnt_capacity_kernel<kCounterCapacity><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, loadcnt_below_capacity_race) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  loadcnt_capacity_kernel<kCounterCapacity - 1><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

TEST_F(Gfx1250RaceTest, loadcnt_exec_zero_capacity_boundary) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  loadcnt_capacity_kernel<kCounterCapacity, true><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, loadcnt_exec_zero_below_capacity_race) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  loadcnt_capacity_kernel<kCounterCapacity - 1, true><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

// A load, `Younger` younger loads, then GLOBAL_INV with EXEC zero, then a use
// of the oldest load's result. GLOBAL_INV counts on LOADcnt (CDNA5 ISA 5.7.1.2)
// and is not skipped for EXEC zero (CDNA5 ISA 3.2.2.1), so even with no active
// lanes it needs a free LOADcnt slot to issue and, at capacity, completes the
// oldest load.
template <int Younger>
__global__ void global_inv_loadcnt_capacity_kernel(const int *src, int *dst) {
  static_assert(Younger < kCounterCapacity);
  int producer, result, saved_exec;
  asm volatile("global_load_b32 %[producer], %[address], off\n"
               ".set race_vgpr, 64\n"
               ".rept %c[younger_loads]\n"
               "global_load_b32 v[race_vgpr], %[address], off\n"
               ".set race_vgpr, race_vgpr + 1\n"
               ".endr\n"
               "s_mov_b32 %[saved_exec], exec_lo\n"
               "s_mov_b32 exec_lo, 0\n"
               "global_inv\n"
               "s_mov_b32 exec_lo, %[saved_exec]\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [result] "=&v"(result),
                 [saved_exec] "=&s"(saved_exec)
               : [address] "v"(&src[threadIdx.x]), [younger_loads] "n"(Younger)
               : "memory", RACE_YOUNGER_VGPR_CLOBBERS);
  asm volatile("s_wait_loadcnt 0" ::: "memory");
  dst[threadIdx.x] = result;
}

TEST_F(Gfx1250RaceTest, global_inv_loadcnt_capacity_boundary) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  global_inv_loadcnt_capacity_kernel<kCounterCapacity - 1><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, global_inv_loadcnt_below_capacity_race) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  global_inv_loadcnt_capacity_kernel<kCounterCapacity - 2><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

// A load, optionally GLOBAL_INV, then s_wait_loadcnt 1 and a use of the load's
// result. GLOBAL_INV counts on LOADcnt (CDNA5 ISA 5.7.1.2), and LLVM orders it
// with VMEM loads, so after it, waiting for one to remain completes the load.
// Without it, the load is the one that remains.
template <bool Invalidate>
__global__ void global_inv_partial_wait_kernel(const int *src, int *dst) {
  int producer, result;
  asm volatile("global_load_b32 %[producer], %[address], off\n"
               ".if %c[invalidate]\n"
               "global_inv\n"
               ".endif\n"
               "s_wait_loadcnt 1\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [result] "=&v"(result)
               : [address] "v"(&src[threadIdx.x]), [invalidate] "n"(Invalidate ? 1 : 0)
               : "memory");
  asm volatile("s_wait_loadcnt 0" ::: "memory");
  dst[threadIdx.x] = result;
}

TEST_F(Gfx1250RaceTest, global_inv_partial_wait_completes_older_load) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  global_inv_partial_wait_kernel<true><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, partial_wait_without_global_inv_race) {
  auto *src = allocWithData<int>(kWave);
  auto *dst = alloc<int>(kWave);
  global_inv_partial_wait_kernel<false><<<1, kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

// Loads and stores use separate counters (CDNA5 ISA 5.7.1), so even a store
// issued against a full STOREcnt says nothing about a pending load.
__global__ void storecnt_pressure_kernel(const int *src, int *scratch, int *dst) {
  int producer, result;
  asm volatile("global_load_b32 %[producer], %[load_address], off\n"
               ".rept %c[stores]\n"
               "global_store_b32 %[store_address], %[store_value], off\n"
               ".endr\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [result] "=&v"(result)
               : [load_address] "v"(&src[threadIdx.x]), [store_address] "v"(&scratch[threadIdx.x]),
                 [store_value] "v"(1), [stores] "n"(kCounterCapacity + 1)
               : "memory");
  asm volatile("s_wait_loadcnt 0\n"
               "s_wait_storecnt 0" ::: "memory");
  dst[threadIdx.x] = result;
}

TEST_F(Gfx1250RaceTest, storecnt_pressure_does_not_advance_loadcnt_race) {
  auto *src = allocWithData<int>(kWave);
  auto *scratch = alloc<int>(kWave);
  auto *dst = alloc<int>(kWave);
  storecnt_pressure_kernel<<<1, kWave>>>(src, scratch, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

// The shared probes issue a DS read, then younger DS reads, then use the
// oldest result. DS operations complete in issue order (CDNA5 ISA 5.7.1.4), so
// the younger reads may share a destination. Each probe fills its LDS word with
// the thread index plus one.
TEST_F(Gfx1250RaceTest, dscnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  lgkmcnt_capacity_kernel<kCounterCapacity><<<1, kWave>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(1, kWave));
}

TEST_F(Gfx1250RaceTest, dscnt_below_capacity_race) {
  lgkmcnt_capacity_kernel<kCounterCapacity - 1><<<1, kWave>>>(alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

// The same program is clean on gfx1151 (mixed_lgkmcnt_capacity_boundary),
// where the scalar load fills the shared LGKMCNT and completes the oldest DS
// read. On gfx1250 the scalar load counts on KMcnt (CDNA5 ISA 5.7.1.1), not
// DScnt, so the DS read stays pending.
TEST_F(Gfx1250RaceTest, kmcnt_pressure_does_not_advance_dscnt_race) {
  mixed_lgkmcnt_capacity_kernel<kCounterCapacity - 1>
      <<<1, kWave>>>(allocWithData<int>(1), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

// Scalar memory loads return out of order (CDNA5 ISA 5.7.1.1), so a full KMcnt
// does not prove which one completed.
__global__ void kmcnt_capacity_kernel(const int *src, int *dst) {
  int producer, result;
  asm volatile("s_load_b32 %[producer], %[address], 0x0\n"
               ".set race_sgpr, 40\n"
               ".rept %c[younger_loads]\n"
               "s_load_b32 s[race_sgpr], %[address], 0x0\n"
               ".set race_sgpr, race_sgpr + 1\n"
               ".endr\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&s"(producer), [result] "=&v"(result)
               : [address] "s"(src), [younger_loads] "n"(kKmcntCapacity)
               : "memory", RACE_YOUNGER_SGPR_CLOBBERS);
  asm volatile("s_wait_kmcnt 0" ::: "memory");
  dst[lane()] = result;
}

TEST_F(Gfx1250RaceTest, kmcnt_capacity_does_not_complete_scalar_loads_race) {
  kmcnt_capacity_kernel<<<1, kWave>>>(allocWithData<int>(1), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kKmcntCapacityRaceExpectation);
}

// An async load into tile 0, `Younger` younger async loads into tiles 1
// onward, then a DS read of tile 0. The instruction offset moves both the
// global and the LDS address (CDNA5 ISA 10.8.1), so each younger load writes
// its own tile.
template <int Younger> __global__ void asynccnt_capacity_kernel(const int *src, int *dst) {
  static_assert(Younger <= kCounterCapacity);
  const uint32_t offset = lane() * kElementBytes;
  asm volatile("global_load_async_to_lds_b32 %[lds], %[offset], %[base]\n"
               ".set race_tile, 1\n"
               ".rept %c[younger_loads]\n"
               "global_load_async_to_lds_b32 %[lds], %[offset], %[base] "
               "offset:race_tile*%c[tile_bytes]\n"
               ".set race_tile, race_tile + 1\n"
               ".endr\n"
               :
               : [lds] "v"(offset), [offset] "v"(offset), [base] "s"(src),
                 [younger_loads] "n"(Younger), [tile_bytes] "n"(kTileBytes)
               : "memory");
  dst[lane()] = ldsReadAndWait(offset);
  asm volatile("s_wait_asynccnt 0" ::: "memory");
}

TEST_F(Gfx1250RaceTest, asynccnt_capacity_boundary) {
  auto *src = allocWithData<int>((kCounterCapacity + 1) * kTileElements);
  auto *dst = alloc<int>(kWave);
  asynccnt_capacity_kernel<kCounterCapacity>
      <<<1, kWave, (kCounterCapacity + 1) * kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, asynccnt_below_capacity_race) {
  auto *src = allocWithData<int>(kCounterCapacity * kTileElements);
  asynccnt_capacity_kernel<kCounterCapacity - 1>
      <<<1, kWave, kCounterCapacity * kTileBytes>>>(src, alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsynccntCapacityRaceExpectation);
}

// Async loads and async stores complete in order only within their own type
// (CDNA5 ISA 10.8). An async load into tile 0, then enough async stores to
// nearly fill ASYNCcnt, then one more async load: the counter is full, but
// neither type alone overflows, so the first load is not proven complete.
__global__ void asynccnt_mixed_kernel(const int *src, int *scratch, int *dst) {
  const uint32_t offset = lane() * kElementBytes;
  ldsFillAndWait(kTileBytes, 100 + lane());
  asm volatile("global_load_async_to_lds_b32 %[lds], %[offset], %[base]\n"
               ".rept %c[stores]\n"
               "global_store_async_from_lds_b32 %[offset], %[lds], %[scratch] "
               "offset:%c[tile_bytes]\n"
               ".endr\n"
               "global_load_async_to_lds_b32 %[lds], %[offset], %[base] "
               "offset:2*%c[tile_bytes]\n"
               :
               : [lds] "v"(offset), [offset] "v"(offset), [base] "s"(src),
                 [scratch] "s"(scratch), [stores] "n"(kCounterCapacity - 1),
                 [tile_bytes] "n"(kTileBytes)
               : "memory");
  dst[lane()] = ldsReadAndWait(offset);
  asm volatile("s_wait_asynccnt 0" ::: "memory");
}

TEST_F(Gfx1250RaceTest, asynccnt_mixed_types_do_not_complete_a_load_race) {
  auto *src = allocWithData<int>(3 * kTileElements);
  auto *scratch = alloc<int>(2 * kTileElements);
  asynccnt_mixed_kernel<<<1, kWave, 3 * kTileBytes>>>(src, scratch, alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsynccntCapacityRaceExpectation);
}

// An async load into tile 0, then younger async loads and an async-counted
// instruction issued with EXEC zero, then a DS read of tile 0. An EXEC-zero
// instruction counts unless the counters its encoding names are all zero (CDNA5
// ISA 3.2.2.1). A VMEM async load names ASYNCcnt, so it holds a slot: with 61
// younger loads, the EXEC-zero load at issue 63 and an active load into tile 63
// at issue 64 fill ASYNCcnt, and the active load's issue completes the oldest
// load only if the EXEC-zero load kept its slot. With `Arrive`, 62 younger loads
// are followed by ds_atomic_async_barrier_arrive_b64 at issue 64, an LDS
// instruction that counts on ASYNCcnt but is skipped whenever DScnt is zero, as
// it is here, so it proves nothing about the pending loads.
template <bool Arrive> __global__ void asynccnt_exec_zero_kernel(const int *src, int *dst) {
  constexpr int kYounger = Arrive ? kCounterCapacity - 1 : kCounterCapacity - 2;
  constexpr uint32_t kCellOffset = (kCounterCapacity + 1) * kTileBytes;
  const uint32_t offset = lane() * kElementBytes;
  int saved_exec;
  asm volatile("global_load_async_to_lds_b32 %[lds], %[offset], %[base]\n"
               ".set race_tile, 1\n"
               ".rept %c[younger_loads]\n"
               "global_load_async_to_lds_b32 %[lds], %[offset], %[base] "
               "offset:race_tile*%c[tile_bytes]\n"
               ".set race_tile, race_tile + 1\n"
               ".endr\n"
               "s_mov_b32 %[saved_exec], exec_lo\n"
               "s_mov_b32 exec_lo, 0\n"
               ".if %c[arrive]\n"
               "ds_atomic_async_barrier_arrive_b64 %[cell]\n"
               "s_mov_b32 exec_lo, %[saved_exec]\n"
               ".else\n"
               "global_load_async_to_lds_b32 %[lds], %[offset], %[base] "
               "offset:race_tile*%c[tile_bytes]\n"
               ".set race_tile, race_tile + 1\n"
               "s_mov_b32 exec_lo, %[saved_exec]\n"
               "global_load_async_to_lds_b32 %[lds], %[offset], %[base] "
               "offset:race_tile*%c[tile_bytes]\n"
               ".endif\n"
               : [saved_exec] "=&s"(saved_exec)
               : [lds] "v"(offset), [offset] "v"(offset), [base] "s"(src), [cell] "v"(kCellOffset),
                 [younger_loads] "n"(kYounger), [tile_bytes] "n"(kTileBytes),
                 [arrive] "n"(Arrive ? 1 : 0)
               : "memory");
  dst[lane()] = ldsReadAndWait(offset);
  asm volatile("s_wait_asynccnt 0" ::: "memory");
}

/// Tiles for the oldest, younger, EXEC-zero and final async loads, plus a
/// barrier cell for the arrive, which writes nothing with EXEC zero.
constexpr int kAsyncExecZeroLdsBytes = (kCounterCapacity + 2) * kTileBytes + 8;

TEST_F(Gfx1250RaceTest, asynccnt_exec_zero_load_capacity_boundary) {
  auto *src = allocWithData<int>((kCounterCapacity + 1) * kTileElements);
  auto *dst = alloc<int>(kWave);
  asynccnt_exec_zero_kernel<false><<<1, kWave, kAsyncExecZeroLdsBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, asynccnt_exec_zero_barrier_arrive_does_not_complete_a_load_race) {
  auto *src = allocWithData<int>((kCounterCapacity + 1) * kTileElements);
  asynccnt_exec_zero_kernel<true><<<1, kWave, kAsyncExecZeroLdsBytes>>>(src, alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kAsynccntCapacityRaceExpectation);
}

// A tensor load of tile 0, `Younger` younger tensor loads of the same data into
// tiles 1 onward, then a DS read of tile 0. Each younger load moves real data
// into its own tile, so the case does not depend on whether a NULL descriptor
// counts on TENSORcnt. Only the LDS offset, descriptor word 1, differs.
template <int Younger> __global__ void tensorcnt_capacity_kernel(TensorDesc tile, int *dst) {
  static_assert(Younger <= kCounterCapacity);
  tensorLoad(tile);
  for (int younger = 1; younger <= Younger; ++younger) {
    TensorDesc next = tile;
    next.group0[1] = younger * kTileBytes;
    tensorLoad(next);
  }
  dst[lane()] = ldsReadAndWait(lane() * kElementBytes);
  waitTensorcnt<0>();
}

TEST_F(Gfx1250RaceTest, tensorcnt_capacity_boundary) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  tensorcnt_capacity_kernel<kCounterCapacity>
      <<<1, kWave, (kCounterCapacity + 1) * kTileBytes>>>(describe({.global = src}), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, tensorcnt_below_capacity_race) {
  auto *src = allocWithData<int>(kTileElements);
  tensorcnt_capacity_kernel<kCounterCapacity - 1>
      <<<1, kWave, kCounterCapacity * kTileBytes>>>(describe({.global = src}), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kTensorcntCapacityRaceExpectation);
}

// Wave 0 writes tile 0, then issues `Younger` younger DS writes to tile 1 with
// no wait, and the workgroup synchronizes. With `Younger` at capacity, the last
// younger write proves the first complete for wave 0, so the barrier orders it
// before wave 1's read. In the race variant, the report is always at wave 1's
// read, because the read follows the barrier, which follows the write's issue.
template <int Younger>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
dscnt_capacity_cross_wave_kernel(int *dst) {
  static_assert(Younger <= kCounterCapacity);
  const int wave = waveIndex();
  const uint32_t offset = lane() * kElementBytes;
  if (wave == 0) {
    asm volatile("ds_store_b32 %[address], %[value]\n"
                 ".rept %c[younger_writes]\n"
                 "ds_store_b32 %[address], %[value] offset:%c[tile_bytes]\n"
                 ".endr\n"
                 :
                 : [address] "v"(offset), [value] "v"(100 + lane()),
                   [younger_writes] "n"(Younger), [tile_bytes] "n"(kTileBytes)
                 : "memory");
  }
  barrier();
  if (wave == 1)
    dst[lane()] = ldsReadAndWait(offset);
  if (wave == 0)
    waitDscnt();
}

TEST_F(Gfx1250RaceTest, dscnt_capacity_cross_wave_barrier) {
  auto *dst = alloc<int>(kWave);
  dscnt_capacity_cross_wave_kernel<kCounterCapacity><<<1, 2 * kWave, 2 * kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, kWave));
}

TEST_F(Gfx1250RaceTest, dscnt_capacity_cross_wave_barrier_race) {
  dscnt_capacity_cross_wave_kernel<kCounterCapacity - 1>
      <<<1, 2 * kWave, 2 * kTileBytes>>>(alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDsWriteThenReadRaceExpectation);
}

// --- FLAT counts on DScnt and on LOADcnt ---

// Every FLAT instruction increments both DScnt and either LOADcnt or STOREcnt
// when it issues, whichever memory its addresses resolve to (CDNA5 ISA
// 5.7.1.3). Its LDS portion completes in order with LDS instructions and its
// VMEM portion with other VMEM loads, so a FLAT fills both counters and counts
// toward partial waits on both, even when its addresses use only one memory.

// The FLAT instruction under test: a load or a store that takes the last slot,
// or a load issued with EXEC zero. With EXEC zero, a FLAT still counts on both
// counters unless DScnt, LOADcnt, STOREcnt, ASYNCcnt and TENSORcnt are all zero
// (CDNA5 ISA 3.2.2.1), and here the younger operations keep them nonzero. The
// EXEC-zero load is followed by an active operation on the counter under test,
// which takes the last slot, so it completes the oldest operation only if the
// EXEC-zero load kept its slot.
// The asm compares a form's value with `.if`, so each value is fixed.
enum class FlatForm { Load = 0, Store = 1, ExecZeroLoad = 2 };

// A DS read, `Younger` younger DS reads, then a FLAT access to global memory
// (for the EXEC-zero form, followed by a DS read), then a use of the oldest DS
// result. A store writes `scratch`, so it cannot conflict with the kernel's own
// stores.
template <int Younger, FlatForm Form = FlatForm::Load>
__global__ void flat_dscnt_capacity_kernel(const int *src, int *scratch, int *dst) {
  static_assert(Younger < kCounterCapacity);
  ldsFillAndWait(0, 100 + lane());
  int producer, younger, flat_result, saved_exec, result;
  asm volatile("ds_load_b32 %[producer], %[address]\n"
               ".rept %c[younger_reads]\n"
               "ds_load_b32 %[younger], %[address]\n"
               ".endr\n"
               ".if %c[form] == 1\n"
               "flat_store_b32 %[store_address], %[store_value]\n"
               ".elseif %c[form] == 2\n"
               "s_mov_b32 %[saved_exec], exec_lo\n"
               "s_mov_b32 exec_lo, 0\n"
               "flat_load_b32 %[flat_result], %[flat_address]\n"
               "s_mov_b32 exec_lo, %[saved_exec]\n"
               "ds_load_b32 %[younger], %[address]\n"
               ".else\n"
               "flat_load_b32 %[flat_result], %[flat_address]\n"
               ".endif\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [younger] "=&v"(younger),
                 [flat_result] "=&v"(flat_result), [saved_exec] "=&s"(saved_exec),
                 [result] "=&v"(result)
               : [address] "v"(lane() * kElementBytes), [flat_address] "v"(&src[lane()]),
                 [store_address] "v"(&scratch[lane()]), [store_value] "v"(1),
                 [younger_reads] "n"(Younger), [form] "n"(static_cast<int>(Form))
               : "memory");
  asm volatile("s_wait_loadcnt 0\n"
               "s_wait_storecnt 0\n"
               "s_wait_dscnt 0" ::: "memory");
  dst[lane()] = result;
}

TEST_F(Gfx1250RaceTest, flat_global_dscnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  flat_dscnt_capacity_kernel<kCounterCapacity - 1>
      <<<1, kWave, kTileBytes>>>(allocWithData<int>(kWave), alloc<int>(kWave), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, kWave));
}

TEST_F(Gfx1250RaceTest, flat_global_dscnt_below_capacity_race) {
  flat_dscnt_capacity_kernel<kCounterCapacity - 2><<<1, kWave, kTileBytes>>>(
      allocWithData<int>(kWave), alloc<int>(kWave), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

// A DS read, `Younger` younger DS reads, then DS_BPERMUTE_B32 or DS_NOP, then a
// use of the oldest DS result. A lane permute uses the LDS hardware without LDS
// memory (CDNA5 ISA 11.2.3), and LDS operations count on DScnt in order (CDNA5
// ISA 5.7.1.4), so the permute takes the last DScnt slot. DS_NOP does too, as
// rocjitsu's memory-wait checker models it.
template <int Younger, bool Nop = false>
__global__ void bpermute_dscnt_capacity_kernel(int *dst) {
  static_assert(Younger < kCounterCapacity);
  ldsFillAndWait(0, 100 + lane());
  int producer, younger, permuted, result;
  asm volatile("ds_load_b32 %[producer], %[address]\n"
               ".rept %c[younger_reads]\n"
               "ds_load_b32 %[younger], %[address]\n"
               ".endr\n"
               ".if %c[nop]\n"
               "ds_nop\n"
               ".else\n"
               "ds_bpermute_b32 %[permuted], %[address], %[address]\n"
               ".endif\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [younger] "=&v"(younger),
                 [permuted] "=&v"(permuted), [result] "=&v"(result)
               : [address] "v"(lane() * kElementBytes), [younger_reads] "n"(Younger),
                 [nop] "n"(Nop ? 1 : 0)
               : "memory");
  asm volatile("s_wait_dscnt 0" ::: "memory");
  dst[lane()] = result;
}

TEST_F(Gfx1250RaceTest, bpermute_dscnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  bpermute_dscnt_capacity_kernel<kCounterCapacity - 1><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, kWave));
}

TEST_F(Gfx1250RaceTest, bpermute_dscnt_below_capacity_race) {
  bpermute_dscnt_capacity_kernel<kCounterCapacity - 2><<<1, kWave, kTileBytes>>>(
      alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

TEST_F(Gfx1250RaceTest, ds_nop_dscnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  bpermute_dscnt_capacity_kernel<kCounterCapacity - 1, true><<<1, kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, kWave));
}

TEST_F(Gfx1250RaceTest, ds_nop_dscnt_below_capacity_race) {
  bpermute_dscnt_capacity_kernel<kCounterCapacity - 2, true><<<1, kWave, kTileBytes>>>(
      alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

// A FLAT store counts on DScnt too, not only on STOREcnt.
TEST_F(Gfx1250RaceTest, flat_global_store_dscnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  flat_dscnt_capacity_kernel<kCounterCapacity - 1, FlatForm::Store>
      <<<1, kWave, kTileBytes>>>(allocWithData<int>(kWave), alloc<int>(kWave), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, kWave));
}

TEST_F(Gfx1250RaceTest, flat_global_store_dscnt_below_capacity_race) {
  flat_dscnt_capacity_kernel<kCounterCapacity - 2, FlatForm::Store><<<1, kWave, kTileBytes>>>(
      allocWithData<int>(kWave), alloc<int>(kWave), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

TEST_F(Gfx1250RaceTest, flat_exec_zero_dscnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  flat_dscnt_capacity_kernel<kCounterCapacity - 2, FlatForm::ExecZeroLoad>
      <<<1, kWave, kTileBytes>>>(allocWithData<int>(kWave), alloc<int>(kWave), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, kWave));
}

TEST_F(Gfx1250RaceTest, flat_exec_zero_dscnt_below_capacity_race) {
  flat_dscnt_capacity_kernel<kCounterCapacity - 3, FlatForm::ExecZeroLoad>
      <<<1, kWave, kTileBytes>>>(allocWithData<int>(kWave), alloc<int>(kWave),
                                 alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

// A global load, `Younger` younger global loads, then a FLAT load from LDS (for
// the EXEC-zero form, followed by a global load into the next free VGPR), then a
// use of the oldest load's result. `tile` is the kernel's only LDS allocation,
// so it starts at offset 0.
template <int Younger, FlatForm Form = FlatForm::Load>
__global__ void flat_loadcnt_capacity_kernel(const int *src, int *dst) {
  static_assert(Younger < kCounterCapacity);
  static_assert(Form != FlatForm::Store);
  __shared__ int tile[kTileElements];
  ldsFillAndWait(0, 100 + lane());
  int producer, flat_result, saved_exec, result;
  asm volatile("global_load_b32 %[producer], %[address], off\n"
               ".set race_vgpr, 64\n"
               ".rept %c[younger_loads]\n"
               "global_load_b32 v[race_vgpr], %[address], off\n"
               ".set race_vgpr, race_vgpr + 1\n"
               ".endr\n"
               ".if %c[form] == 2\n"
               "s_mov_b32 %[saved_exec], exec_lo\n"
               "s_mov_b32 exec_lo, 0\n"
               "flat_load_b32 %[flat_result], %[flat_address]\n"
               "s_mov_b32 exec_lo, %[saved_exec]\n"
               "global_load_b32 v[race_vgpr], %[address], off\n"
               ".else\n"
               "flat_load_b32 %[flat_result], %[flat_address]\n"
               ".endif\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [flat_result] "=&v"(flat_result),
                 [saved_exec] "=&s"(saved_exec), [result] "=&v"(result)
               : [address] "v"(&src[lane()]), [flat_address] "v"(&tile[lane()]),
                 [younger_loads] "n"(Younger), [form] "n"(static_cast<int>(Form))
               : "memory", RACE_YOUNGER_VGPR_CLOBBERS);
  asm volatile("s_wait_loadcnt 0\n"
               "s_wait_dscnt 0" ::: "memory");
  dst[lane()] = result;
}

TEST_F(Gfx1250RaceTest, flat_lds_loadcnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  flat_loadcnt_capacity_kernel<kCounterCapacity - 1><<<1, kWave>>>(allocWithData<int>(kWave), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, flat_lds_loadcnt_below_capacity_race) {
  flat_loadcnt_capacity_kernel<kCounterCapacity - 2>
      <<<1, kWave>>>(allocWithData<int>(kWave), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

TEST_F(Gfx1250RaceTest, flat_exec_zero_loadcnt_capacity_boundary) {
  auto *dst = alloc<int>(kWave);
  flat_loadcnt_capacity_kernel<kCounterCapacity - 2, FlatForm::ExecZeroLoad>
      <<<1, kWave>>>(allocWithData<int>(kWave), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, flat_exec_zero_loadcnt_below_capacity_race) {
  flat_loadcnt_capacity_kernel<kCounterCapacity - 3, FlatForm::ExecZeroLoad>
      <<<1, kWave>>>(allocWithData<int>(kWave), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

// A DS read, then a FLAT load from global memory, then a DScnt wait that
// allows `Remaining` operations to stay outstanding, then a use of the DS
// result. DScnt holds both, so allowing one completes the DS read.
template <int Remaining>
__global__ void flat_global_partial_dscnt_wait_kernel(const int *src, int *dst) {
  ldsFillAndWait(0, 100 + lane());
  int producer, flat_result, result;
  asm volatile("ds_load_b32 %[producer], %[address]\n"
               "flat_load_b32 %[flat_result], %[flat_address]\n"
               "s_wait_dscnt %c[remaining]\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [flat_result] "=&v"(flat_result),
                 [result] "=&v"(result)
               : [address] "v"(lane() * kElementBytes), [flat_address] "v"(&src[lane()]),
                 [remaining] "n"(Remaining)
               : "memory");
  asm volatile("s_wait_loadcnt 0\n"
               "s_wait_dscnt 0" ::: "memory");
  dst[lane()] = result;
}

TEST_F(Gfx1250RaceTest, flat_global_partial_dscnt_wait) {
  auto *dst = alloc<int>(kWave);
  flat_global_partial_dscnt_wait_kernel<1>
      <<<1, kWave, kTileBytes>>>(allocWithData<int>(kWave), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100, kWave));
}

TEST_F(Gfx1250RaceTest, flat_global_partial_dscnt_wait_race) {
  flat_global_partial_dscnt_wait_kernel<2>
      <<<1, kWave, kTileBytes>>>(allocWithData<int>(kWave), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDscntCapacityRaceExpectation);
}

// A global load, then a FLAT load from LDS, then a LOADcnt wait that allows
// `Remaining` operations to stay outstanding, then a use of the global load's
// result. LOADcnt holds both, so allowing one completes the global load.
template <int Remaining>
__global__ void flat_lds_partial_loadcnt_wait_kernel(const int *src, int *dst) {
  __shared__ int tile[kTileElements];
  ldsFillAndWait(0, 100 + lane());
  int producer, flat_result, result;
  asm volatile("global_load_b32 %[producer], %[address], off\n"
               "flat_load_b32 %[flat_result], %[flat_address]\n"
               "s_wait_loadcnt %c[remaining]\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [flat_result] "=&v"(flat_result),
                 [result] "=&v"(result)
               : [address] "v"(&src[lane()]), [flat_address] "v"(&tile[lane()]),
                 [remaining] "n"(Remaining)
               : "memory");
  asm volatile("s_wait_loadcnt 0\n"
               "s_wait_dscnt 0" ::: "memory");
  dst[lane()] = result;
}

TEST_F(Gfx1250RaceTest, flat_lds_partial_loadcnt_wait) {
  auto *dst = alloc<int>(kWave);
  flat_lds_partial_loadcnt_wait_kernel<1><<<1, kWave>>>(allocWithData<int>(kWave), dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0, kWave));
}

TEST_F(Gfx1250RaceTest, flat_lds_partial_loadcnt_wait_race) {
  flat_lds_partial_loadcnt_wait_kernel<2>
      <<<1, kWave>>>(allocWithData<int>(kWave), alloc<int>(kWave));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLoadcntCapacityRaceExpectation);
}

#undef RACE_YOUNGER_VGPR_CLOBBERS
#undef RACE_YOUNGER_SGPR_CLOBBERS

// --- Split barriers: a barrier orders what a wave completed before its
// --- signal, for waves past their wait ---
//
// s_barrier_signal does not block and waits for no memory counter; only
// s_barrier_wait blocks, until every wave of the workgroup has signalled or
// ended (CDNA5 ISA 5.6 and 15.3). An access is therefore ordered before the
// barrier only if its wave completed it before its own signal, and after the
// barrier only if the accessing wave issued it after its own wait. Each race
// case moves one completing wait or one access to the wrong side of its wave's
// signal or wait. Where either conflicting access can issue first, the case
// accepts either report direction. Two cases use global flags to delay a
// reader until another wave has signalled, without guaranteeing completion
// of the conflicting LDS write or of the barrier round.

/// Where the issuing wave waits for its LDS access, relative to its signal.
enum class Completion { BeforeSignal, AfterSignal };

/// The LDS byte offset of this lane's int in tile `tile`.
__device__ inline uint32_t tileSlot(int tile = 0) {
  return tile * kTileBytes + lane() * kElementBytes;
}

static constexpr RaceExpectation kDsReadThenWriteRaceExpectation{
    .findings = FindingCount::One,
    .type = "LDS",
    .access = "write",
    .producer = "ds_load_b32",
    .consumer = "ds_store_b32",
};

/// Publish that this wave has reached this point. Callers must account for
/// any LDS completion ordered before this store: a wave that observes the
/// flag also observes that completion, which makes its later LDS access safe.
/// The race detector does not model ordering through global memory and would
/// still report that access, so the race cases raise their flag before the
/// completion they leave unordered.
__device__ inline void raise(int *flag) { __atomic_store_n(flag, 1, __ATOMIC_RELAXED); }

/// Spin until another wave raises `flag`.
__device__ inline void awaitRaised(const int *flag) {
  while (__atomic_load_n(flag, __ATOMIC_RELAXED) == 0) {
  }
}

/// `expected` as exactly one report, by an access of `wave`.
constexpr RaceExpectation byWave(RaceExpectation expected, int wave) {
  expected.findings = FindingCount::One;
  expected.wave = wave;
  return expected;
}

// Wave 0 writes its tile; wave 1 reads it after the barrier. The flag delays
// wave 1's signal until wave 0 has signalled. In the race variant the flag
// precedes the write's completion wait, so it does not make the read safe.
template <Completion When>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_ds_write_kernel(int *dst, int *writer_signaled) {
  if (waveIndex() == 0) {
    ldsWrite(tileSlot(), lane() + 1);
    if constexpr (When == Completion::BeforeSignal)
      waitDscnt();
    barrierSignal();
    raise(writer_signaled);
    if constexpr (When == Completion::AfterSignal)
      waitDscnt();
    barrierWait();
  } else {
    awaitRaised(writer_signaled);
    barrierSignal();
    barrierWait();
    dst[lane()] = ldsReadAndWait(tileSlot());
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_ds_write) {
  auto *dst = alloc<int>(kWave);
  auto *writer_signaled = allocFilled<int>(1, 0);
  split_barrier_ds_write_kernel<Completion::BeforeSignal>
      <<<1, 2 * kWave, kTileBytes>>>(dst, writer_signaled);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(1));
}

// The write's completion wait follows wave 0's signal and flag publication,
// so neither the barrier nor the flag guarantees completion before the read.
TEST_F(Gfx1250RaceTest, split_barrier_ds_write_wait_after_signal_race) {
  auto *dst = alloc<int>(kWave);
  auto *writer_signaled = allocFilled<int>(1, 0);
  split_barrier_ds_write_kernel<Completion::AfterSignal>
      <<<1, 2 * kWave, kTileBytes>>>(dst, writer_signaled);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kDsWriteThenReadRaceExpectation, 1));
}

// Wave 1 reads its own tile; wave 0 overwrites it after the barrier.
template <Completion When>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_ds_read_kernel(int *dst) {
  if (waveIndex() == 1) {
    ldsFillAndWait(0, lane() + 1);
    const int value = ldsReadNoWait(tileSlot());
    if constexpr (When == Completion::BeforeSignal)
      waitDscnt();
    barrierSignal();
    if constexpr (When == Completion::AfterSignal)
      waitDscnt();
    barrierWait();
    dst[lane()] = value;
  } else {
    barrierSignal();
    barrierWait();
    ldsFillAndWait(0, -1);
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_ds_read) {
  auto *dst = alloc<int>(kWave);
  split_barrier_ds_read_kernel<Completion::BeforeSignal><<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(1));
}

// The read's completion wait follows wave 1's signal, so wave 0 can overwrite
// the tile while the read is still pending.
TEST_F(Gfx1250RaceTest, split_barrier_ds_read_wait_after_signal_race) {
  auto *dst = alloc<int>(kWave);
  split_barrier_ds_read_kernel<Completion::AfterSignal><<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kDsReadThenWriteRaceExpectation, 0));
}

// Wave 0 issues its write after its signal, so the barrier does not order the
// write at all, although wave 0 waits for it before its own s_barrier_wait.
// Wave 1 reads after its wait. Whichever access runs second reports the race.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_write_after_signal_kernel(int *dst) {
  if (waveIndex() == 0) {
    barrierSignal();
    ldsWrite(tileSlot(), lane() + 1);
    waitDscnt();
    barrierWait();
  } else {
    barrierSignal();
    barrierWait();
    dst[lane()] = ldsReadAndWait(tileSlot());
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_write_after_signal_race) {
  auto *dst = alloc<int>(kWave);
  split_barrier_write_after_signal_kernel<<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({byWave(kDsWriteThenReadRaceExpectation, 1),
                 byWave(kDsReadThenWriteRaceExpectation, 0)});
}

// Wave 0 writes and releases its tile; wave 1 reads it before its own wait,
// so the read is not ordered after the write. Whichever access runs second
// reports the race.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_read_before_wait_kernel(int *dst) {
  if (waveIndex() == 0) {
    ldsWrite(tileSlot(), lane() + 1);
    waitDscnt();
    barrierSignal();
    barrierWait();
  } else {
    barrierSignal();
    dst[lane()] = ldsReadAndWait(tileSlot());
    barrierWait();
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_read_before_wait_race) {
  auto *dst = alloc<int>(kWave);
  split_barrier_read_before_wait_kernel<<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({byWave(kDsWriteThenReadRaceExpectation, 1),
                 byWave(kDsReadThenWriteRaceExpectation, 0)});
}

// Wave 0 writes and releases its tile. Wave 1 reads it after its wait; wave 2
// reads it before its wait. The flag announces only wave 1's signal, so wave
// 2 can read before wave 0 has completed or even issued its write. Wave 1's
// read is safe; wave 2's read can report RAW or cause wave 0 to report WAR.
__global__ __attribute__((amdgpu_flat_work_group_size(3 * kWave, 3 * kWave))) void
split_barrier_reader_in_window_kernel(int *dst, int *reader_signaled) {
  const int wave = waveIndex();
  if (wave == 0) {
    ldsWrite(tileSlot(), lane() + 1);
    waitDscnt();
    barrierSignal();
    barrierWait();
  } else if (wave == 1) {
    barrierSignal();
    raise(reader_signaled);
    barrierWait();
    dst[lane()] = ldsReadAndWait(tileSlot());
  } else {
    barrierSignal();
    awaitRaised(reader_signaled);
    dst[kWave + lane()] = ldsReadAndWait(tileSlot());
    barrierWait();
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_reader_in_window_race) {
  auto *dst = alloc<int>(2 * kWave);
  auto *reader_signaled = allocFilled<int>(1, 0);
  split_barrier_reader_in_window_kernel<<<1, 3 * kWave, kTileBytes>>>(dst, reader_signaled);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({byWave(kDsWriteThenReadRaceExpectation, 2),
                 byWave(kDsReadThenWriteRaceExpectation, 0)});
  // Wave 1's read is ordered after the write.
  ExpectValues(dst, range(1));
}

// Wave 0 waits for its write after its first signal and before its second.
// The second barrier therefore orders the write before wave 1's read.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_completed_in_window_kernel(int *dst) {
  if (waveIndex() == 0) {
    ldsWrite(tileSlot(), lane() + 1);
    barrierSignal();
    waitDscnt();
    barrierWait();
    barrier();
  } else {
    barrier();
    barrier();
    dst[lane()] = ldsReadAndWait(tileSlot());
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_completed_in_window_ordered_by_next_round) {
  auto *dst = alloc<int>(kWave);
  split_barrier_completed_in_window_kernel<<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(1));
}

// Each wave publishes its tile before its signal, then works on LDS between
// its signal and its wait: it reads its own tile back and writes a scratch
// tile only it uses. Neither access conflicts with the other wave's, so the
// window needs no barrier. After its wait each wave reads the other's tile.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_private_work_in_window_kernel(int *dst) {
  const int wave = waveIndex();
  const int scratch = 2 + wave;
  ldsWrite(tileSlot(wave), (wave + 1) * 100 + lane());
  waitDscnt();
  barrierSignal();
  const int own = ldsReadAndWait(tileSlot(wave));
  ldsWrite(tileSlot(scratch), own + 1);
  waitDscnt();
  barrierWait();
  const int other = ldsReadAndWait(tileSlot(1 - wave));
  dst[wave * kWave + lane()] = other + ldsReadAndWait(tileSlot(scratch));
}

TEST_F(Gfx1250RaceTest, split_barrier_private_work_in_window) {
  auto *dst = alloc<int>(2 * kWave);
  split_barrier_private_work_in_window_kernel<<<1, 2 * kWave, 4 * kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  // Each lane adds the other wave's value to its own value plus one: the two
  // waves' values are 100 + lane and 200 + lane.
  std::vector<int> expected(2 * kWave);
  for (int index = 0; index < 2 * kWave; ++index)
    expected[index] = 301 + 2 * (index % kWave);
  ExpectValues(dst, expected);
}

/// A transfer between global memory and an LDS tile, and the counter it
/// completes on: tensor DMA on TENSORcnt, or an async copy on ASYNCcnt.
enum class Transfer { Tensor, Async };

/// Load tile 0 from global memory without waiting.
template <Transfer Kind>
__device__ inline void loadTile(const TensorDesc &desc, const int *src) {
  if constexpr (Kind == Transfer::Tensor)
    tensorLoad(desc);
  else
    asyncLoadToLds(src, 0);
}

/// Store tile 0 to global memory without waiting.
template <Transfer Kind> __device__ inline void storeTile(const TensorDesc &desc, int *dst) {
  if constexpr (Kind == Transfer::Tensor)
    tensorStore(desc);
  else
    asyncStoreFromLds(dst, 0);
}

/// Wait for every transfer of `Kind` this wave has issued.
template <Transfer Kind> __device__ inline void waitTransfers() {
  if constexpr (Kind == Transfer::Tensor)
    waitTensorcnt<0>();
  else
    waitAsynccnt<0>();
}

// Wave 0 loads a tile; wave 1 reads it after the barrier. The tensor load takes
// `desc` and the async load `src`.
template <Transfer Kind, Completion When>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_load_kernel(TensorDesc desc, const int *src, int *dst) {
  if (waveIndex() == 0) {
    loadTile<Kind>(desc, src);
    if constexpr (When == Completion::BeforeSignal)
      waitTransfers<Kind>();
    barrierSignal();
    if constexpr (When == Completion::AfterSignal)
      waitTransfers<Kind>();
    barrierWait();
  } else {
    barrierSignal();
    barrierWait();
    dst[lane()] = ldsReadAndWait(tileSlot());
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_tensor_load) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  split_barrier_load_kernel<Transfer::Tensor, Completion::BeforeSignal>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = src}), nullptr, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, split_barrier_tensor_load_wait_after_signal_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  split_barrier_load_kernel<Transfer::Tensor, Completion::AfterSignal>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = src}), nullptr, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kTensorLoadThenReadRaceExpectation, 1));
}

TEST_F(Gfx1250RaceTest, split_barrier_async_load) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  split_barrier_load_kernel<Transfer::Async, Completion::BeforeSignal>
      <<<1, 2 * kWave, kTileBytes>>>(TensorDesc{}, src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(0));
}

TEST_F(Gfx1250RaceTest, split_barrier_async_load_wait_after_signal_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *dst = alloc<int>(kWave);
  split_barrier_load_kernel<Transfer::Async, Completion::AfterSignal>
      <<<1, 2 * kWave, kTileBytes>>>(TensorDesc{}, src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kAsyncLoadThenReadRaceExpectation, 1));
}

// Wave 0 fills its tile and stores it; wave 1 overwrites the tile after the
// barrier. The tensor store takes `desc` and the async store `dst`.
template <Transfer Kind, Completion When>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_store_source_kernel(TensorDesc desc, int *dst) {
  if (waveIndex() == 0) {
    ldsFillAndWait(0, 100 + lane());
    storeTile<Kind>(desc, dst);
    if constexpr (When == Completion::BeforeSignal)
      waitTransfers<Kind>();
    barrierSignal();
    if constexpr (When == Completion::AfterSignal)
      waitTransfers<Kind>();
    barrierWait();
  } else {
    barrierSignal();
    barrierWait();
    ldsFillAndWait(0, -1);
  }
}

TEST_F(Gfx1250RaceTest, split_barrier_tensor_store_source) {
  auto *dst = alloc<int>(kTileElements);
  split_barrier_store_source_kernel<Transfer::Tensor, Completion::BeforeSignal>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = dst}), nullptr);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100));
}

TEST_F(Gfx1250RaceTest, split_barrier_tensor_store_source_wait_after_signal_race) {
  auto *dst = alloc<int>(kTileElements);
  split_barrier_store_source_kernel<Transfer::Tensor, Completion::AfterSignal>
      <<<1, 2 * kWave, kTileBytes>>>(describe({.global = dst}), nullptr);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kTensorStoreThenWriteRaceExpectation, 1));
}

TEST_F(Gfx1250RaceTest, split_barrier_async_store_source) {
  auto *dst = alloc<int>(kTileElements);
  split_barrier_store_source_kernel<Transfer::Async, Completion::BeforeSignal>
      <<<1, 2 * kWave, kTileBytes>>>(TensorDesc{}, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(100));
}

TEST_F(Gfx1250RaceTest, split_barrier_async_store_source_wait_after_signal_race) {
  auto *dst = alloc<int>(kTileElements);
  split_barrier_store_source_kernel<Transfer::Async, Completion::AfterSignal>
      <<<1, 2 * kWave, kTileBytes>>>(TensorDesc{}, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kAsyncStoreThenWriteRaceExpectation, 1));
}

/// Where wave 0 reads the exited wave's tile, relative to its own wait.
enum class ReadPoint { AfterWait, BeforeWait };

// Wave 1 writes its tile, waits for the write, and ends without signalling.
// The barrier completes once wave 0 has signalled and wave 1 has ended, in
// either order (CDNA5 ISA 5.6). Wave 0 acquires it only at its wait.
template <ReadPoint Read>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_exited_writer_kernel(int *dst) {
  if (waveIndex() == 1) {
    ldsWrite(tileSlot(), lane() + 1);
    waitDscnt();
    return;
  }
  barrierSignal();
  if constexpr (Read == ReadPoint::BeforeWait)
    dst[lane()] = ldsReadAndWait(tileSlot());
  barrierWait();
  if constexpr (Read == ReadPoint::AfterWait)
    dst[lane()] = ldsReadAndWait(tileSlot());
}

TEST_F(Gfx1250RaceTest, split_barrier_exited_writer) {
  auto *dst = alloc<int>(kWave);
  split_barrier_exited_writer_kernel<ReadPoint::AfterWait><<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, range(1));
}

TEST_F(Gfx1250RaceTest, split_barrier_exited_writer_read_before_wait_race) {
  auto *dst = alloc<int>(kWave);
  split_barrier_exited_writer_kernel<ReadPoint::BeforeWait><<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectAnyRace({byWave(kDsWriteThenReadRaceExpectation, 0),
                 byWave(kDsReadThenWriteRaceExpectation, 1)});
}

// Wave 0 signals before the implicit completion wait at S_ENDPGM. Wave 1 can
// pass its barrier wait before that completion. Its read issues after the
// write but can race with it. CDNA5 ISA 5.6 discourages signalling then exiting
// because it can leave the barrier unusable; this checks the detector's report
// for that sequence, without relying on guaranteed hardware termination.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
split_barrier_signal_then_exit_kernel(int *dst) {
  if (waveIndex() == 0) {
    ldsWrite(tileSlot(), lane() + 1);
    barrierSignal();
    return;
  }
  barrierSignal();
  barrierWait();
  dst[lane()] = ldsReadAndWait(tileSlot());
}

TEST_F(Gfx1250RaceTest, split_barrier_signal_then_exit_race) {
  auto *dst = alloc<int>(kWave);
  split_barrier_signal_then_exit_kernel<<<1, 2 * kWave, kTileBytes>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kDsWriteThenReadRaceExpectation, 1));
}

// A double-buffered loop. In each round every wave writes its slot of one
// buffer, waits, and signals; in the window it loads its next input; after its
// wait it reads the next wave's slot. A slot is rewritten two rounds after it
// was read, and the reader waited for that read before signalling the round in
// between, so the loop has no write-after-read race.
constexpr int kPingPongWaves = 4;
constexpr int kPingPongRounds = 8;
/// The round in which the race variant's wave 1 waits after signalling.
constexpr int kPingPongRaceRound = 5;

__device__ inline uint32_t pingPongSlot(int buffer, int wave) {
  return tileSlot(buffer * kPingPongWaves + wave);
}

template <bool Race>
__global__ __attribute__((amdgpu_flat_work_group_size(kPingPongWaves * kWave,
                                                      kPingPongWaves * kWave))) void
split_barrier_pingpong_kernel(const int *src, int *dst) {
  const int wave = waveIndex();
  const int reader_of = (wave + 1) % kPingPongWaves;
  int next = src[wave * kWave + lane()];
  int sum = 0;
  for (int round = 0; round < kPingPongRounds; ++round) {
    ldsWrite(pingPongSlot(round & 1, wave), next);
    const bool late = Race && round == kPingPongRaceRound && wave == 1;
    if (!late)
      waitDscnt();
    barrierSignal();
    if (late)
      waitDscnt();
    if (round + 1 < kPingPongRounds)
      next = src[((round + 1) * kPingPongWaves + wave) * kWave + lane()];
    barrierWait();
    sum += ldsReadAndWait(pingPongSlot(round & 1, reader_of));
  }
  dst[wave * kWave + lane()] = sum;
}

/// Each wave's sums: the inputs the next wave wrote, over every round.
std::vector<int> pingPongSums() {
  std::vector<int> sums(kPingPongWaves * kWave, 0);
  for (int wave = 0; wave < kPingPongWaves; ++wave)
    for (int lane = 0; lane < kWave; ++lane)
      for (int round = 0; round < kPingPongRounds; ++round)
        sums[wave * kWave + lane] +=
            (round * kPingPongWaves + (wave + 1) % kPingPongWaves) * kWave + lane;
  return sums;
}

TEST_F(Gfx1250RaceTest, split_barrier_pingpong) {
  auto *src = allocWithData<int>(kPingPongRounds * kPingPongWaves * kWave);
  auto *dst = alloc<int>(kPingPongWaves * kWave);
  split_barrier_pingpong_kernel<false>
      <<<1, kPingPongWaves * kWave, 2 * kPingPongWaves * kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, pingPongSums());
}

// Wave 1 waits for its round-5 write after signalling. Wave 0 is its only
// reader, in buffer 1 (round 5 is odd).
TEST_F(Gfx1250RaceTest, split_barrier_pingpong_wait_after_signal_race) {
  auto *src = allocWithData<int>(kPingPongRounds * kPingPongWaves * kWave);
  auto *dst = alloc<int>(kPingPongWaves * kWave);
  split_barrier_pingpong_kernel<true>
      <<<1, kPingPongWaves * kWave, 2 * kPingPongWaves * kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Exactly one report, by wave 0, and it is in wave 1's slot of buffer 1.
  ExpectRace(byWave(kDsWriteThenReadRaceExpectation, 0));
  constexpr int kRacingSlot = (1 * kPingPongWaves + 1) * kTileBytes;
  const auto parsed = rocjitsu::test::parseRaceLogFromEnvironment();
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  for (const auto &record : parsed.records)
    EXPECT_TRUE(record.reg >= kRacingSlot && record.reg < kRacingSlot + kTileBytes)
        << record.reg;
}

// --- Cluster loads to LDS (cluster_load_async_to_lds_*) and the lanes of an
// --- async load ---
//
// A multicast load returns data only to the waves that requested it, each into
// its own workgroup's LDS (CDNA5 ISA 10.7): "Each workgroup identified by the
// mask in the cluster is expected to make the same memory request (one wave
// per workgroup) ... data is returned to the waves which made requests." So a
// cluster load is an LDS write in the workgroup that issues it, on ASYNCcnt,
// and needs the same wait and barrier as an async load. A workgroup that does
// not request receives nothing.

/// Multicast masks for a cluster of two workgroups: M0[n] selects workgroup n
/// of the cluster (CDNA5 ISA 10.7).
constexpr uint32_t kClusterRank0 = 0b01;
constexpr uint32_t kClusterRank1 = 0b10;
constexpr uint32_t kClusterBothRanks = kClusterRank0 | kClusterRank1;

/// The LDS address of a __shared__ array.
template <typename T> __device__ inline uint32_t ldsAddress(const T *shared) {
  return static_cast<uint32_t>(reinterpret_cast<uintptr_t>(shared));
}

/// This workgroup's index in its cluster, as a scalar. For the clusters these
/// tests launch, one cluster of two workgroups, it equals blockIdx.x.
__device__ inline uint32_t clusterRank() { return __builtin_amdgcn_cluster_workgroup_id_x(); }

/// Copy `src[lane]` into the LDS int at `tile_offset + lane * 4` with a
/// cluster load whose multicast mask is `mask`, without waiting; wait with
/// waitAsynccnt(). The mask travels in M0, which is restored afterwards.
__device__ inline void clusterLoadToLds(const int *src, uint32_t tile_offset, uint32_t mask) {
  uint32_t saved_m0;
  asm volatile("s_mov_b32 %[saved], m0\n"
               "s_mov_b32 m0, %[mask]\n"
               "cluster_load_async_to_lds_b32 %[lds], %[offset], %[base]\n"
               "s_mov_b32 m0, %[saved]"
               : [saved] "=&s"(saved_m0)
               : [mask] "s"(mask), [lds] "v"(tile_offset + lane() * kElementBytes),
                 [offset] "v"(lane() * kElementBytes), [base] "s"(src)
               : "memory");
}

/// The cluster barrier: one wave per workgroup signals, and every wave of the
/// cluster waits (CDNA5 ISA 5.6.6).
__device__ inline void clusterBarrierSignal() { asm volatile("s_barrier_signal -3" ::: "memory"); }
__device__ inline void clusterBarrierWait() { asm volatile("s_barrier_wait -3" ::: "memory"); }

/// `first` and `second`, concatenated: the two workgroups' halves of an output.
std::vector<int> bothWorkgroups(std::vector<int> first, const std::vector<int> &second) {
  first.insert(first.end(), second.begin(), second.end());
  return first;
}

static constexpr RaceExpectation kClusterLoadThenReadRaceExpectation{
    .type = "LDS",
    .access = "read",
    .producer = "cluster_load_async_to_lds_b32",
    .consumer = "ds_load_b32",
};

static constexpr RaceExpectation kReadThenClusterLoadRaceExpectation{
    .type = "LDS",
    .access = "write",
    .producer = "ds_load_b32",
    .consumer = "cluster_load_async_to_lds_b32",
};

/// In each workgroup, wave 0 loads a tile with a cluster load and wave 1 reads
/// it into its workgroup's half of `dst`. Wave 1 may read only after wave 0
/// waits and the workgroup passes a barrier.
template <uint32_t Mask, SyncMode Mode>
__device__ inline void clusterLoadCrossWave(const int *src, int *dst, uint32_t tile) {
  const int wave = waveIndex();
  if (wave == 0) {
    clusterLoadToLds(src, tile, Mask);
    if (Mode != SyncMode::BarrierOnly)
      waitAsynccnt<0>();
  }
  if (Mode != SyncMode::WaitOnly)
    barrier();
  if (wave == 1)
    dst[blockIdx.x * kWave + lane()] = ldsReadAndWait(tile + lane() * kElementBytes);
  // A wave does not end with a load in flight. This wait follows the barrier,
  // so it orders nothing for wave 1.
  if (wave == 0 && Mode == SyncMode::BarrierOnly)
    waitAsynccnt<0>();
}

template <uint32_t Mask, SyncMode Mode>
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(2 * kWave, 2 * kWave)))
__global__ void cluster_load_cross_wave_kernel(const int *src, int *dst) {
  __shared__ int tile[kTileElements];
  clusterLoadCrossWave<Mask, Mode>(src, dst, ldsAddress(tile));
}

TEST_F(Gfx1250RaceTest, cluster_load_cross_wave) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_cross_wave_kernel<kClusterBothRanks, SyncMode::WaitAndBarrier>,
                src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), range(0)));
}

TEST_F(Gfx1250RaceTest, cluster_load_cross_wave_no_asynccnt_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_cross_wave_kernel<kClusterBothRanks, SyncMode::BarrierOnly>,
                src, dst);
  sync();
  ExpectRace(byWave(kClusterLoadThenReadRaceExpectation, 1));
}

TEST_F(Gfx1250RaceTest, cluster_load_cross_wave_no_barrier_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_cross_wave_kernel<kClusterBothRanks, SyncMode::WaitOnly>,
                src, dst);
  sync();
  // Without a barrier the waves run in either order, so the race is found
  // in one of two directions: by wave 1's read after the load, or by wave
  // 0's load after the read. Whichever workgroup reports first, its report
  // covers both instructions for the dispatch, so there is exactly one.
  ExpectAnyRace({byWave(kClusterLoadThenReadRaceExpectation, 1),
                 byWave(kReadThenClusterLoadRaceExpectation, 0)});
}

// Both workgroups of a cluster run the same code, and a race that both have
// is reported once (see launchCluster()), so a symmetric race case cannot
// tell whether each workgroup's load is tracked. Here only workgroup 1 is
// racy: wave 0 of each workgroup loads its tile with a mask of both ranks,
// but only workgroup 0's wave waits before the barrier. The report can only
// come from workgroup 1, whose own request is checked in its own LDS. Wave 0
// waits after the barrier in both workgroups, which orders nothing for wave
// 1's read.
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(2 * kWave, 2 * kWave)))
__global__ void cluster_load_rank_one_no_asynccnt_kernel(const int *src, int *dst) {
  __shared__ int tile[kTileElements];
  const uint32_t tile_offset = ldsAddress(tile);
  const int wave = waveIndex();
  if (wave == 0) {
    clusterLoadToLds(src, tile_offset, kClusterBothRanks);
    if (clusterRank() == 0)
      waitAsynccnt<0>();
  }
  barrier();
  if (wave == 0)
    waitAsynccnt<0>();
  else
    dst[blockIdx.x * kWave + lane()] = ldsReadAndWait(tile_offset + lane() * kElementBytes);
}

TEST_F(Gfx1250RaceTest, cluster_load_rank_one_no_asynccnt_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_rank_one_no_asynccnt_kernel, src, dst);
  sync();
  ExpectRace(byWave(kClusterLoadThenReadRaceExpectation, 1));
  // Workgroup 0's half of `dst` is read after its wave's wait and the barrier.
  ExpectValues(dst, range(0));
}

// A cluster load at an LDS barrier cell. A barrier cell is a 64-bit LDS word
// holding a pending count and a phase (CDNA5 ISA 11.2.2, Table 70). A wave
// arrives at it with ds_atomic_async_barrier_arrive_b64, an async operation
// (5.3) that stays in order with the wave's async loads to LDS (10.8,
// 11.2.2); when the pending count rolls under, the phase changes, and a wave
// that polls the cell and sees the new phase proceeds. The requesting wave of
// a multicast load can inform other waves of its completion "via barriers or
// memory atomics initiated from the requesting wave" (10.7), and the detector
// takes the async arrive to be in order with a cluster load as it is with a
// global async load: the arrival orders the wave's pending cluster load for
// the waves that read the cell, with no s_wait_asynccnt.

/// The low bit of a cell's phase. The phase is bits [31:WIDTH] of the cell's
/// low dword (CDNA5 ISA 11.2.2, Table 70); RocJITsu models WIDTH = 29, one of
/// the widths the ISA lists, so the phase starts at bit 29. The phase is
/// decremented each time it completes, so this bit alternates.
constexpr int kClusterCellPhaseBit = 29;

/// Initialize the cell at `cell_offset` for `arrivals` arrivals per phase, in
/// phase zero, and wait for the store. The pending count and the initial
/// count both hold `arrivals - 1`: the count rolls under on the last arrival
/// (CDNA5 ISA 11.2.2, "the pending_count is initialized to COUNT-1").
__device__ inline void clusterCellInit(uint32_t cell_offset, uint32_t arrivals) {
  const uint64_t state = (static_cast<uint64_t>(arrivals - 1) << 32) | (arrivals - 1);
  asm volatile("ds_store_b64 %0, %1\n"
               "s_wait_dscnt 0" ::"v"(cell_offset),
               "v"(state)
               : "memory");
}

/// Arrive at the cell in order with this wave's async loads, without waiting.
/// Every active lane arrives once.
__device__ inline void clusterCellArriveAsync(uint32_t cell_offset) {
  asm volatile("ds_atomic_async_barrier_arrive_b64 %0" ::"v"(cell_offset) : "memory");
}

/// Polls of a cell before a wave gives up on its phase. A phase that never
/// completes then shows as wrong values or a race in the case, not as a hang.
constexpr int kClusterCellMaxPolls = 100000;

/// Poll the cell until its first phase completes, which sets the low bit of
/// the phase, sleeping between polls, for at most kClusterCellMaxPolls polls.
__device__ inline void clusterCellWaitFirstPhase(uint32_t cell_offset) {
  for (int poll = 0; poll < kClusterCellMaxPolls; ++poll) {
    int state;
    asm volatile("ds_load_b32 %0, %1\n"
                 "s_wait_dscnt 0"
                 : "=v"(state)
                 : "v"(cell_offset)
                 : "memory");
    if (((__builtin_amdgcn_readfirstlane(state) >> kClusterCellPhaseBit) & 1) == 1)
      return;
    asm volatile("s_sleep 1" ::: "memory");
  }
}

/// What wave 0 does around its cluster load.
enum class ClusterArrive {
  WaitThenArrive, ///< Load, s_wait_asynccnt 0, arrive.
  ArriveNoWait,   ///< Load, arrive; no s_wait_asynccnt before the arrive.
  ArriveThenLoad, ///< Arrive, load: the arrival is not ordered after the load.
};

// In each workgroup, wave 0 initializes a cell for one arrival from each of
// its lanes, and a barrier orders that for wave 1. Wave 0 then loads the tile
// with a cluster load and arrives at the cell; wave 1 polls the cell and
// reads the tile into its workgroup's half of `dst` once it sees the phase.
template <uint32_t Mask, ClusterArrive Arrive>
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(2 * kWave, 2 * kWave)))
__global__ void cluster_load_async_arrive_kernel(const int *src, int *dst) {
  __shared__ int tile[kTileElements];
  __shared__ uint64_t cell;
  const uint32_t tile_offset = ldsAddress(tile);
  const uint32_t cell_offset = ldsAddress(&cell);
  const int wave = waveIndex();
  if (wave == 0)
    clusterCellInit(cell_offset, kWave);
  barrier();
  if (wave == 0) {
    if constexpr (Arrive == ClusterArrive::ArriveThenLoad)
      clusterCellArriveAsync(cell_offset);
    clusterLoadToLds(src, tile_offset, Mask);
    if constexpr (Arrive == ClusterArrive::WaitThenArrive)
      waitAsynccnt<0>();
    if constexpr (Arrive != ClusterArrive::ArriveThenLoad)
      clusterCellArriveAsync(cell_offset);
    // A wave does not end with async operations in flight. This wait follows
    // the arrive, so the arrival carries nothing it completes.
    waitAsynccnt<0>();
  } else {
    clusterCellWaitFirstPhase(cell_offset);
    dst[blockIdx.x * kWave + lane()] = ldsReadAndWait(tile_offset + lane() * kElementBytes);
  }
}

TEST_F(Gfx1250RaceTest, cluster_load_async_arrive) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(
      cluster_load_async_arrive_kernel<kClusterBothRanks, ClusterArrive::WaitThenArrive>,
      src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), range(0)));
}

// The producer does not wait on ASYNCcnt before it arrives: its arrival hands
// the load off.
TEST_F(Gfx1250RaceTest, cluster_load_async_arrive_no_asynccnt) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_async_arrive_kernel<kClusterBothRanks, ClusterArrive::ArriveNoWait>,
                src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), range(0)));
}

// A mask of zero is a global async load (CDNA5 ISA 10.7), handed off the same
// way.
TEST_F(Gfx1250RaceTest, cluster_load_mask_zero_async_arrive_no_asynccnt) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_async_arrive_kernel<0, ClusterArrive::ArriveNoWait>,
                src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), range(0)));
}

// The load is issued after the arrival, which therefore does not order it.
// Wave 1 may read before or after the load issues, so the race is found in
// one of two directions, once for the dispatch (see launchCluster()).
TEST_F(Gfx1250RaceTest, cluster_load_after_async_arrive_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(
      cluster_load_async_arrive_kernel<kClusterBothRanks, ClusterArrive::ArriveThenLoad>,
      src, dst);
  sync();
  ExpectAnyRace({byWave(kClusterLoadThenReadRaceExpectation, 1),
                 byWave(kReadThenClusterLoadRaceExpectation, 0)});
}

// A mask of zero is a non-multicast load that returns to the requesting
// workgroup (CDNA5 ISA 10.7): an ordinary async load.
TEST_F(Gfx1250RaceTest, cluster_load_mask_zero) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_cross_wave_kernel<0, SyncMode::WaitAndBarrier>,
                src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), range(0)));
}

TEST_F(Gfx1250RaceTest, cluster_load_mask_zero_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_cross_wave_kernel<0, SyncMode::BarrierOnly>,
                src, dst);
  sync();
  ExpectRace(byWave(kClusterLoadThenReadRaceExpectation, 1));
}

// Outside a cluster the load is downgraded to a global load (CDNA5 ISA 10.7)
// and writes its own workgroup's LDS whatever the mask says. The mask here
// names only workgroup 1; both workgroups still receive their own data.
template <SyncMode Mode>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
cluster_load_outside_a_cluster_kernel(const int *src, int *dst) {
  __shared__ int tile[kTileElements];
  clusterLoadCrossWave<kClusterRank1, Mode>(src, dst, ldsAddress(tile));
}

TEST_F(Gfx1250RaceTest, cluster_load_outside_a_cluster) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  cluster_load_outside_a_cluster_kernel<SyncMode::WaitAndBarrier><<<2, 2 * kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), range(0)));
}

TEST_F(Gfx1250RaceTest, cluster_load_outside_a_cluster_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  cluster_load_outside_a_cluster_kernel<SyncMode::BarrierOnly><<<2, 2 * kWave>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(byWave(kClusterLoadThenReadRaceExpectation, 1));
}

// Each wave loads its own tile and reads it back. The requesting wave itself
// needs s_wait_asynccnt before it reads the destination.
template <bool Wait>
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(2 * kWave, 2 * kWave)))
__global__ void cluster_load_same_wave_kernel(const int *src, int *dst) {
  __shared__ int tiles[2 * kTileElements];
  const uint32_t tile = ldsAddress(tiles) + waveIndex() * kTileBytes;
  clusterLoadToLds(src, tile, kClusterBothRanks);
  if constexpr (Wait)
    waitAsynccnt<0>();
  dst[blockIdx.x * 2 * kWave + threadIdx.x] = ldsReadAndWait(tile + lane() * kElementBytes);
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, cluster_load_same_wave) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(4 * kWave);
  launchCluster(cluster_load_same_wave_kernel<true>, src, dst);
  sync();
  ExpectNoRace();
  const auto workgroup = bothWorkgroups(range(0), range(0)); // Two waves.
  ExpectValues(dst, bothWorkgroups(workgroup, workgroup));
}

TEST_F(Gfx1250RaceTest, cluster_load_same_wave_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(4 * kWave);
  launchCluster(cluster_load_same_wave_kernel<false>, src, dst);
  sync();
  ExpectRace(kClusterLoadThenReadRaceExpectation);
}

// The cluster barrier operates on workgroups (CDNA5 ISA 5.6.6). The detector
// treats it as ordering, within a workgroup, what the signalling wave
// completed before its signal: wave 0 loads, waits, and signals the cluster
// barrier; wave 1 reads after waiting on it. Without the wait the load is in
// flight at the signal.
template <bool Wait>
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(2 * kWave, 2 * kWave)))
__global__ void cluster_load_cluster_barrier_kernel(const int *src, int *dst) {
  __shared__ int tile[kTileElements];
  const uint32_t base = ldsAddress(tile);
  const int wave = waveIndex();
  barrier();
  if (wave == 0) {
    clusterLoadToLds(src, base, kClusterBothRanks);
    if constexpr (Wait)
      waitAsynccnt<0>();
    clusterBarrierSignal();
  }
  clusterBarrierWait();
  if (wave == 1)
    dst[blockIdx.x * kWave + lane()] = ldsReadAndWait(base + lane() * kElementBytes);
  waitAsynccnt<0>();
}

TEST_F(Gfx1250RaceTest, cluster_load_cluster_barrier) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_cluster_barrier_kernel<true>, src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), range(0)));
}

TEST_F(Gfx1250RaceTest, cluster_load_cluster_barrier_no_asynccnt_race) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_cluster_barrier_kernel<false>, src, dst);
  sync();
  ExpectRace(byWave(kClusterLoadThenReadRaceExpectation, 1));
}

/// Which workgroups' wave 0 issues the load, and with which mask.
enum class ClusterRequest {
  /// Only workgroup 0 requests, with a mask naming both workgroups.
  OnlyRank0,
  /// Only workgroup 0 requests, with a mask naming only workgroup 1.
  PeerOnlyMask,
};

// Wave 1 of each workgroup fills the tile with kUnwrittenValue. After a
// barrier, wave 0 issues the load and waits; after a second barrier wave 1
// reads the tile into its workgroup's half of `dst`.
template <ClusterRequest Request>
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(2 * kWave, 2 * kWave)))
__global__ void cluster_load_recipients_kernel(const int *src, int *dst) {
  __shared__ int tile[kTileElements];
  const uint32_t base = ldsAddress(tile);
  const int wave = waveIndex();
  const uint32_t rank = clusterRank();
  if (wave == 1)
    ldsFillAndWait(base, kUnwrittenValue);
  barrier();
  if (wave == 0) {
    if (rank == 0) {
      clusterLoadToLds(src, base,
                       Request == ClusterRequest::OnlyRank0 ? kClusterBothRanks : kClusterRank1);
    }
    waitAsynccnt<0>();
  }
  barrier();
  if (wave == 1)
    dst[rank * kWave + lane()] = ldsReadAndWait(base + lane() * kElementBytes);
}

// Data returns to the waves that requested it (CDNA5 ISA 10.7). Workgroup 1 is
// named by the mask but makes no request, so its LDS is untouched and nothing
// in it races.
TEST_F(Gfx1250RaceTest, cluster_load_only_one_workgroup_requests) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_recipients_kernel<ClusterRequest::OnlyRank0>,
                src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, bothWorkgroups(range(0), std::vector<int>(kWave, kUnwrittenValue)));
}

// M0[n] = 0 means workgroup n does not receive the data (CDNA5 ISA 10.7): a
// load whose mask leaves out its own workgroup writes no LDS there. Workgroup
// 1, which the mask names, makes no request and so receives nothing either.
TEST_F(Gfx1250RaceTest, cluster_load_peer_only_mask) {
  auto *src = allocWithData<int>(kTileElements), *dst = alloc<int>(2 * kWave);
  launchCluster(cluster_load_recipients_kernel<ClusterRequest::PeerOnlyMask>,
                src, dst);
  sync();
  ExpectNoRace();
  ExpectValues(dst, std::vector<int>(2 * kWave, kUnwrittenValue));
}

// One wave per workgroup is expected to make the request (CDNA5 ISA 10.7).
// Here both waves of each workgroup do, into the same tile: an LDS write/write
// conflict, reported when LDS WAW checking is on.
__attribute__((cluster_dims(2, 1, 1), amdgpu_flat_work_group_size(2 * kWave, 2 * kWave)))
__global__ void cluster_load_two_waves_kernel(const int *src) {
  __shared__ int tile[kTileElements];
  clusterLoadToLds(src, ldsAddress(tile), kClusterBothRanks);
  waitAsynccnt<0>();
  barrier();
}

TEST_F(Gfx1250RaceTest, cluster_load_two_waves_waw_race) {
  auto *src = allocWithData<int>(kTileElements);
  launchCluster(cluster_load_two_waves_kernel, src);
  sync();
  // Whichever wave runs second reports, at the one load instruction.
  ExpectRace({.type = "LDS",
              .access = "write",
              .producer = "cluster_load_async_to_lds_b32",
              .consumer = "cluster_load_async_to_lds_b32"});
}

// The same with async loads in one ordinary workgroup.
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
async_load_two_waves_kernel(const int *src) {
  asyncLoadToLds(src, 0);
  waitAsynccnt<0>();
  barrier();
}

TEST_F(Gfx1250RaceTest, async_load_two_waves_waw_race) {
  auto *src = allocWithData<int>(kTileElements);
  async_load_two_waves_kernel<<<1, 2 * kWave, kTileBytes>>>(src);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Whichever wave runs second reports, at the one load instruction.
  ExpectRace({.type = "LDS",
              .access = "write",
              .producer = "global_load_async_to_lds_b32",
              .consumer = "global_load_async_to_lds_b32"});
}

// An async load writes each lane's element at that lane's own LDS address
// (CDNA5 ISA 10.8.1). Wave 0's lane i writes the int at slot 2i, leaving the
// odd slots alone. Wave 1 fills and reads back the odd slots with no barrier:
// they are not the load's bytes. In the race case it reads the even slots.
template <bool ReadWritten>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
async_load_scattered_lanes_kernel(const int *src, int *gaps, int *data) {
  const uint32_t even = lane() * 2 * kElementBytes;
  const uint32_t odd = even + kElementBytes;
  const int wave = waveIndex();
  if (wave == 0) {
    asm volatile("global_load_async_to_lds_b32 %[lds], %[offset], %[base]"
                 :
                 : [lds] "v"(even), [offset] "v"(lane() * kElementBytes), [base] "s"(src)
                 : "memory");
    waitAsynccnt<0>();
  } else {
    ldsWrite(odd, kUnwrittenValue);
    waitDscnt();
    gaps[lane()] = ldsReadAndWait(ReadWritten ? even : odd);
  }
  barrier();
  if (wave == 1)
    data[lane()] = ldsReadAndWait(even);
}

TEST_F(Gfx1250RaceTest, async_load_scattered_lanes) {
  auto *src = allocWithData<int>(kTileElements);
  auto *gaps = alloc<int>(kWave), *data = alloc<int>(kWave);
  async_load_scattered_lanes_kernel<false><<<1, 2 * kWave, 2 * kTileBytes>>>(src, gaps, data);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(gaps, std::vector<int>(kWave, kUnwrittenValue));
  ExpectValues(data, range(0));
}

TEST_F(Gfx1250RaceTest, async_load_scattered_lanes_race) {
  auto *src = allocWithData<int>(kTileElements);
  auto *gaps = alloc<int>(kWave), *data = alloc<int>(kWave);
  async_load_scattered_lanes_kernel<true><<<1, 2 * kWave, 2 * kTileBytes>>>(src, gaps, data);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // The waves run in either order, so the race is reported in one of two
  // directions, once: by wave 1's read of the even slots when the load came
  // first, or by wave 0's load when the read did. The read of `data` follows
  // wave 0's wait and the barrier.
  ExpectAnyRace({{.type = "LDS",
                  .access = "read",
                  .wave = 1,
                  .producer = "global_load_async_to_lds_b32",
                  .consumer = "ds_load_b32"},
                 {.type = "LDS",
                  .access = "write",
                  .wave = 0,
                  .producer = "ds_load_b32",
                  .consumer = "global_load_async_to_lds_b32"}});
}

// The wide async loads write their whole element at each lane's address
// (CDNA5 ISA 10.8.1): 8 bytes for b64, 16 for b128. Wave 0's lane i loads
// element i; wave 1 reads the last int of it after the barrier.
template <int Ints, bool Wait>
__global__ __attribute__((amdgpu_flat_work_group_size(2 * kWave, 2 * kWave))) void
async_load_wide_kernel(const int *src, int *dst) {
  const uint32_t element = lane() * Ints * kElementBytes;
  if (waveIndex() == 0) {
    if constexpr (Ints == 2) {
      asm volatile("global_load_async_to_lds_b64 %[lds], %[offset], %[base]"
                   :
                   : [lds] "v"(element), [offset] "v"(element), [base] "s"(src)
                   : "memory");
    } else {
      asm volatile("global_load_async_to_lds_b128 %[lds], %[offset], %[base]"
                   :
                   : [lds] "v"(element), [offset] "v"(element), [base] "s"(src)
                   : "memory");
    }
    if constexpr (Wait)
      waitAsynccnt<0>();
  }
  barrier();
  if (waveIndex() == 1)
    dst[lane()] = ldsReadAndWait(element + (Ints - 1) * kElementBytes);
  waitAsynccnt<0>();
}

/// The last int of each lane's `ints`-int element of an allocWithData() source.
std::vector<int> lastIntOfEachElement(int ints) {
  std::vector<int> values(kWave);
  for (int index = 0; index < kWave; ++index)
    values[index] = index * ints + ints - 1;
  return values;
}

/// Wave 1's read of an element that wave 0 loaded with `producer` and did not
/// wait for.
constexpr RaceExpectation wideAsyncLoadThenRead(const char *producer) {
  return {.type = "LDS",
          .access = "read",
          .wave = 1,
          .producer = producer,
          .consumer = "ds_load_b32"};
}

TEST_F(Gfx1250RaceTest, async_load_b64) {
  auto *src = allocWithData<int>(2 * kTileElements), *dst = alloc<int>(kWave);
  async_load_wide_kernel<2, true><<<1, 2 * kWave, 2 * kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, lastIntOfEachElement(2));
}

TEST_F(Gfx1250RaceTest, async_load_b64_race) {
  auto *src = allocWithData<int>(2 * kTileElements), *dst = alloc<int>(kWave);
  async_load_wide_kernel<2, false><<<1, 2 * kWave, 2 * kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(wideAsyncLoadThenRead("global_load_async_to_lds_b64"));
}

TEST_F(Gfx1250RaceTest, async_load_b128) {
  auto *src = allocWithData<int>(4 * kTileElements), *dst = alloc<int>(kWave);
  async_load_wide_kernel<4, true><<<1, 2 * kWave, 4 * kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(dst, lastIntOfEachElement(4));
}

TEST_F(Gfx1250RaceTest, async_load_b128_race) {
  auto *src = allocWithData<int>(4 * kTileElements), *dst = alloc<int>(kWave);
  async_load_wide_kernel<4, false><<<1, 2 * kWave, 4 * kTileBytes>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(wideAsyncLoadThenRead("global_load_async_to_lds_b128"));
}

} // namespace
