// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT
//
// HIP race detection end-to-end tests.
//
// Each test launches one or more kernels through the rocjitsu emulator
// with the race detector selected in the test config. After hipDeviceSynchronize(),
// the test parses the structured race log to verify that races were
// (or were not) detected.
//
// The pytest race adapter runs each TEST_F in its own process (via --gtest_filter)
// and private working directory. The plugin writes to the config's sinks.dir;
// the matcher requires RJ_SINK_DIR to be the absolute cwd/plugins path and reads
// ./plugins/race.log. The adapter sets both paths; see README.md for direct runs.
//
// Naming convention:
//   _race suffix = expects race, no suffix = expects no race.
//   Paired tests share a base name (e.g. vgpr_waitcnt / vgpr_waitcnt_race).
//
#include <gtest/gtest.h>
#include <hip/hip_runtime.h>

#include "race_test_support.hpp"

#include <cstdint>
#include <cstdio>
#include <vector>

using rocjitsu::test::FindingCount;
using rocjitsu::test::LdsLoad;
using rocjitsu::test::RaceExpectation;
using rocjitsu::test::global_to_lds_same_wave_kernel;
using rocjitsu::test::lgkmcnt_capacity_kernel;
using rocjitsu::test::mixed_lgkmcnt_capacity_kernel;
using rocjitsu::test::vmcnt_capacity_kernel;
using rocjitsu::test::wide_scalar_lgkmcnt_capacity_kernel;

using Gfx950RaceTest = rocjitsu::test::RaceTestBase;

// ============================================================
// Tests
// ============================================================

// --- VGPR waitcnt ---

__global__ void vgpr_no_race_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  asm volatile(
      "global_load_dword %0, %1, off\n"
      "s_waitcnt vmcnt(0)\n"
      : "=v"(val) : "v"(&src[tid])
  );
  dst[tid] = val;
}

static constexpr RaceExpectation kVgprWaitcntRaceExpectation{
    .kernel = "vgpr_race_kernel",
    .type = "VGPR",
    .access = "read",
    .wave = 0,
    .lane = 0,
    .producer = "global_load_dword",
    .consumer = "global_store_dword",
};

__global__ void vgpr_race_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  asm volatile(
      "global_load_dword %0, %1, off\n"
      // BUG: missing s_waitcnt vmcnt(0).
      "s_nop 0\n"
      : "=v"(val) : "v"(&src[tid])
  );
  dst[tid] = val;
}

TEST_F(Gfx950RaceTest, vgpr_waitcnt) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  vgpr_no_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, vgpr_waitcnt_race) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  vgpr_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kVgprWaitcntRaceExpectation);
}

// --- Returning GLOBAL atomics ---

// CDNA4's EXPCNT is unused. VMCNT alone makes the returned atomic value
// readable; an EXP-only wait must not hide the missing VMCNT dependency.
template <bool VmWait, bool ExpWait, bool Masked>
__global__ void global_atomic_wait_kernel(unsigned *values, unsigned *output) {
  unsigned lane = threadIdx.x;
  if (!Masked || lane == 0) {
    unsigned old;
    asm volatile("global_atomic_add %[old], %[address], %[increment], off sc0\n"
                 "s_waitcnt vmcnt(%c[vm]) expcnt(%c[exp]) lgkmcnt(15)\n"
                 "v_mov_b32 %[old], %[old]\n"
                 : [old] "=&v"(old)
                 : [address] "v"(values + lane), [increment] "v"(1u), [vm] "n"(VmWait ? 0 : 63),
                   [exp] "n"(ExpWait ? 0 : 7)
                 : "memory");
    output[lane] = old;
  }
}

template <bool VmWait, bool ExpWait, bool Masked> void check_global_atomic_values() {
  std::vector<unsigned> input(64), result(64, 0xdeadbeef);
  for (unsigned lane = 0; lane < input.size(); ++lane)
    input[lane] = lane + 11;
  unsigned *values = nullptr, *output = nullptr;
  RACE_HIP_CHECK(hipMalloc(&values, input.size() * sizeof(unsigned)));
  RACE_HIP_CHECK(hipMalloc(&output, result.size() * sizeof(unsigned)));
  RACE_HIP_CHECK(
      hipMemcpy(values, input.data(), input.size() * sizeof(unsigned), hipMemcpyHostToDevice));
  RACE_HIP_CHECK(
      hipMemcpy(output, result.data(), result.size() * sizeof(unsigned), hipMemcpyHostToDevice));
  global_atomic_wait_kernel<VmWait, ExpWait, Masked><<<1, 64>>>(values, output);
  RACE_HIP_CHECK(hipGetLastError());
  RACE_HIP_CHECK(hipDeviceSynchronize());
  RACE_HIP_CHECK(
      hipMemcpy(input.data(), values, input.size() * sizeof(unsigned), hipMemcpyDeviceToHost));
  RACE_HIP_CHECK(
      hipMemcpy(result.data(), output, result.size() * sizeof(unsigned), hipMemcpyDeviceToHost));
  for (unsigned lane = 0; lane < input.size(); ++lane) {
    const bool active = !Masked || lane == 0;
    EXPECT_EQ(input[lane], lane + 11 + unsigned(active));
    // Only waited results and untouched lanes have required values.
    if (VmWait || !active)
      EXPECT_EQ(result[lane], active ? lane + 11 : 0xdeadbeef);
  }
  RACE_HIP_CHECK(hipFree(output));
  RACE_HIP_CHECK(hipFree(values));
}

static constexpr RaceExpectation kGlobalAtomicWaitRaceExpectation{
    .kernel = "global_atomic_wait_kernel",
    .type = "VGPR",
    .wave = 0,
    .lane = 0,
    .producer = "global_atomic_add",
    .consumer = "v_mov_b32",
};

TEST_F(Gfx950RaceTest, global_atomic_vmcnt) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<true, false, false>()));
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_atomic_both_waits) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<true, true, false>()));
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_atomic_no_wait_race) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<false, false, false>()));
  ExpectReadModifyWriteAndLaterUse(kGlobalAtomicWaitRaceExpectation, "global_store_dword");
}

TEST_F(Gfx950RaceTest, global_atomic_expcnt_only_race) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<false, true, false>()));
  ExpectReadModifyWriteAndLaterUse(kGlobalAtomicWaitRaceExpectation, "global_store_dword");
}

// Each EXEC mask gets its own process and report assertion: a finding from
// the full-wave launch must not hide a missed dependency in the masked launch.
TEST_F(Gfx950RaceTest, global_atomic_masked_vmcnt) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<true, false, true>()));
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_atomic_masked_both_waits) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<true, true, true>()));
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_atomic_masked_no_wait_race) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<false, false, true>()));
  ExpectReadModifyWriteAndLaterUse(kGlobalAtomicWaitRaceExpectation, "global_store_dword");
}

TEST_F(Gfx950RaceTest, global_atomic_masked_expcnt_only_race) {
  ASSERT_NO_FATAL_FAILURE((check_global_atomic_values<false, true, true>()));
  ExpectReadModifyWriteAndLaterUse(kGlobalAtomicWaitRaceExpectation, "global_store_dword");
}

// --- Generic FLAT result waits ---

// Generic FLAT uses the counters for its resolved memory domains: VMCNT for
// global/scratch requests and LGKMCNT for LDS requests. An unused domain must
// neither delay the result nor advance older requests through counter pressure.
// https://github.com/ROCm/rocm-systems/issues/12237
static constexpr int kFlatVmcntNoWait = 63;
static constexpr int kFlatLgkmcntNoWait = 15;

template <int Vmcnt, int Lgkmcnt>
__global__ void flat_global_wait_kernel(const float *src, float *dst) {
  const int tid = threadIdx.x + blockIdx.x * blockDim.x;
  const uint64_t address = reinterpret_cast<uint64_t>(&src[tid]);
  float value;
  asm volatile("flat_load_dword %[value], %[address]\n"
               "s_waitcnt vmcnt(%c[vmcnt]) lgkmcnt(%c[lgkmcnt])\n"
               : [value] "=v"(value)
               : [address] "v"(address), [vmcnt] "n"(Vmcnt), [lgkmcnt] "n"(Lgkmcnt)
               : "memory");
  dst[tid] = value;
}

template <int Vmcnt, int Lgkmcnt> __global__ void flat_lds_wait_kernel(int *dst) {
  __shared__ int lds[64];
  const int tid = static_cast<int>(threadIdx.x);
  lds[tid] = tid + 1;
  __syncthreads();

  const uint64_t address = reinterpret_cast<uint64_t>(&lds[tid]);
  int value;
  asm volatile("flat_load_dword %[value], %[address]\n"
               "s_waitcnt vmcnt(%c[vmcnt]) lgkmcnt(%c[lgkmcnt])\n"
               : [value] "=v"(value)
               : [address] "v"(address), [vmcnt] "n"(Vmcnt), [lgkmcnt] "n"(Lgkmcnt)
               : "memory");
  dst[tid] = value;
}

static constexpr RaceExpectation kFlatPartialWaitRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "flat_load_dword",
    .consumer = "global_store_dword",
};

TEST_F(Gfx950RaceTest, flat_global_wait_both) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  flat_global_wait_kernel<0, 0><<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_global_vmcnt_only) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  flat_global_wait_kernel<0, kFlatLgkmcntNoWait><<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_global_lgkmcnt_only_race) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  flat_global_wait_kernel<kFlatVmcntNoWait, 0><<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kFlatPartialWaitRaceExpectation);
}

TEST_F(Gfx950RaceTest, flat_lds_wait_both) {
  flat_lds_wait_kernel<0, 0><<<1, 64>>>(alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_lds_vmcnt_only_race) {
  flat_lds_wait_kernel<0, kFlatLgkmcntNoWait><<<1, 64>>>(alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kFlatPartialWaitRaceExpectation);
}

TEST_F(Gfx950RaceTest, flat_lds_lgkmcnt_only) {
  flat_lds_wait_kernel<kFlatVmcntNoWait, 0><<<1, 64>>>(alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

// Match the runtime copy sequence: both the load and its consumer are FLAT.
// Keep the consumer inside the assembly so compiler-inserted waits cannot hide
// the missing-wait control. The final wait is after the hazardous consumption.
template <int Vmcnt>
__global__ void flat_global_copy_kernel(const int *src, int *dst) {
  const int tid = static_cast<int>(threadIdx.x);
  int value;
  asm volatile("flat_load_dword %[value], %[src]\n"
               "s_waitcnt vmcnt(%c[vmcnt])\n"
               "flat_store_dword %[dst], %[value]\n"
               "s_waitcnt vmcnt(0) lgkmcnt(0)\n"
               : [value] "=&v"(value)
               : [src] "v"(&src[tid]), [dst] "v"(&dst[tid]), [vmcnt] "n"(Vmcnt)
               : "memory");
}

TEST_F(Gfx950RaceTest, flat_global_copy_vmcnt) {
  auto *src = allocWithData<int>(64), *dst = alloc<int>(64);
  flat_global_copy_kernel<0><<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();

  std::vector<int> result(64);
  RACE_HIP_CHECK(hipMemcpy(result.data(), dst, result.size() * sizeof(int), hipMemcpyDeviceToHost));
  for (int lane = 0; lane < 64; ++lane)
    EXPECT_EQ(result[lane], lane) << "lane " << lane;
}

TEST_F(Gfx950RaceTest, flat_global_copy_missing_vmcnt_race) {
  auto *src = allocWithData<int>(64), *dst = alloc<int>(64);
  flat_global_copy_kernel<kFlatVmcntNoWait><<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace({.findings = FindingCount::OneOrMore,
              .kernel = "flat_global_copy_kernel",
              .type = "VGPR",
              .access = "read",
              .producer = "flat_load_dword",
              .consumer = "flat_store_dword"});
}

// TODO(newling): Add mixed LDS/global HIP cases once functional routing is fixed
// (https://github.com/ROCm/rocm-systems/issues/11456). The active C++ regression
// FlatLoadReadyLanesKnownFalsePositives records the remaining ready-lane false
// reports in https://github.com/ROCm/rocm-systems/issues/12237 without relying on
// the broken mixed-space transfers.

// --- All-ones wait operands ---

// CDNA1-CDNA4 use the all-ones wait operand as both the no-wait encoding and
// the maximum number of outstanding counter tokens.
static constexpr int kCdnaLgkmcntCapacity = 15;
static constexpr int kCdnaVmcntCapacity = 63;

__global__ void vmcnt_no_wait_race_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  asm volatile(
      "global_load_dword %[value], %[address], off\n"
      "s_waitcnt vmcnt(%c[no_wait])\n"
      : [value] "=v"(val)
      : [address] "v"(&src[tid]), [no_wait] "n"(kCdnaVmcntCapacity));
  dst[tid] = val;
}

static constexpr RaceExpectation kVmcntNoWaitRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "global_load_dword",
    .consumer = "global_store_dword",
};

TEST_F(Gfx950RaceTest, vmcnt_no_wait_race) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  vmcnt_no_wait_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kVmcntNoWaitRaceExpectation);
}

__global__ void lgkmcnt_no_wait_race_kernel(int *dst) {
  int tid = threadIdx.x;
  __syncthreads();

  int val;
  asm volatile(
      "ds_read_b32 %[value], %[address]\n"
      "s_waitcnt lgkmcnt(%c[no_wait])\n"
      : [value] "=v"(val)
      : [address] "v"(tid * 4), [no_wait] "n"(kCdnaLgkmcntCapacity)
      : "memory");
  dst[tid] = val;
}

static constexpr RaceExpectation kLgkmcntNoWaitRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "ds_read_b32",
    .consumer = "global_store_dword",
};

TEST_F(Gfx950RaceTest, lgkmcnt_no_wait_race) {
  auto *dst = alloc<int>(64);
  // The assembly reads 64 dwords from LDS offset zero. It has no C++ LDS
  // accesses, so the launch must reserve the backing storage.
  lgkmcnt_no_wait_race_kernel<<<1, 64, 64 * sizeof(int)>>>(dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLgkmcntNoWaitRaceExpectation);
}

// --- Counter-capacity backpressure ---

// The shared kernels consume the oldest result after a configurable number of
// younger operations. At capacity it is safe; one operation below still races.

static constexpr RaceExpectation kLgkmcntBelowCapacityRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "ds_read_b32",
    .consumer = "v_mov_b32",
};

TEST_F(Gfx950RaceTest, lgkmcnt_capacity_boundary) {
  lgkmcnt_capacity_kernel<kCdnaLgkmcntCapacity><<<1, 64>>>(alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, lgkmcnt_below_capacity_race) {
  lgkmcnt_capacity_kernel<kCdnaLgkmcntCapacity - 1><<<1, 64>>>(alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLgkmcntBelowCapacityRaceExpectation);
}

TEST_F(Gfx950RaceTest, mixed_lgkmcnt_capacity_boundary) {
  mixed_lgkmcnt_capacity_kernel<kCdnaLgkmcntCapacity - 1>
      <<<1, 64>>>(allocWithData<int>(1), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, mixed_lgkmcnt_below_capacity_race) {
  mixed_lgkmcnt_capacity_kernel<kCdnaLgkmcntCapacity - 2>
      <<<1, 64>>>(allocWithData<int>(1), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLgkmcntBelowCapacityRaceExpectation);
}

TEST_F(Gfx950RaceTest, wide_scalar_lgkmcnt_capacity_boundary) {
  wide_scalar_lgkmcnt_capacity_kernel<kCdnaLgkmcntCapacity - 2>
      <<<1, 64>>>(allocWithData<uint64_t>(1), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, wide_scalar_lgkmcnt_below_capacity_race) {
  wide_scalar_lgkmcnt_capacity_kernel<kCdnaLgkmcntCapacity - 3>
      <<<1, 64>>>(allocWithData<uint64_t>(1), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLgkmcntBelowCapacityRaceExpectation);
}

static constexpr RaceExpectation kVmcntBelowCapacityRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "global_load_dword",
    .consumer = "v_mov_b32",
};

TEST_F(Gfx950RaceTest, vmcnt_capacity_boundary) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  vmcnt_capacity_kernel<kCdnaVmcntCapacity><<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, vmcnt_below_capacity_race) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  vmcnt_capacity_kernel<kCdnaVmcntCapacity - 1><<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kVmcntBelowCapacityRaceExpectation);
}

// --- FLAT participation under counter pressure (#12237) ---

// Generic FLAT reserves both counters for either address route. A full
// counter forces the oldest ordered load to complete before FLAT can issue.
// With one slot available, the same consumer still needs an explicit wait.
template <bool FlatIsLds, bool WaitForLds, int PriorLoads = kCdnaLgkmcntCapacity>
__global__ void flat_after_lgkmcnt_loads_kernel(const int *src, int *dst) {
  __shared__ int lds[64];
  const int tid = static_cast<int>(threadIdx.x);
  lds[tid] = tid + 1;
  __syncthreads();
  const uint64_t flat_address = FlatIsLds ? reinterpret_cast<uint64_t>(&lds[tid])
                                        : reinterpret_cast<uint64_t>(&src[tid]);
  // Reserve a different VGPR for each filler to avoid unrelated LDS WAW hazards.
  int producer, flat_result, result;
  asm volatile("s_waitcnt vmcnt(0) lgkmcnt(0)\n"
               "ds_read_b32 %[producer], %[lds_address]\n"
               ".set .Lflat_lds_filler%=, 16\n"
               ".rept %c[younger_reads]\n"
               "ds_read_b32 v[.Lflat_lds_filler%=], %[lds_address]\n"
               ".set .Lflat_lds_filler%=, .Lflat_lds_filler%= + 1\n"
               ".endr\n"
               "flat_load_dword %[flat_result], %[flat_address]\n"
               "s_waitcnt lgkmcnt(%c[lgkmcnt])\n"
               "v_mov_b32 %[result], %[producer]\n"
               "s_waitcnt vmcnt(0) lgkmcnt(0)\n"
               : [producer] "=&v"(producer), [flat_result] "=&v"(flat_result),
                 [result] "=&v"(result)
               : [lds_address] "v"(tid * 4), [flat_address] "v"(flat_address),
                 [younger_reads] "n"(PriorLoads - 1),
                 [lgkmcnt] "n"(WaitForLds ? 0 : kFlatLgkmcntNoWait)
               : "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23", "v24", "v25",
                 "v26", "v27", "v28", "v29", "memory");
  dst[tid] = result;
}

template <bool FlatIsLds, bool WaitForVmem, int PriorLoads = kCdnaVmcntCapacity>
__global__ void flat_after_vmcnt_loads_kernel(const int *src, int *dst) {
  __shared__ int lds[64];
  const int tid = static_cast<int>(threadIdx.x);
  lds[tid] = tid + 1;
  __syncthreads();
  const uint64_t flat_address = FlatIsLds ? reinterpret_cast<uint64_t>(&lds[tid])
                                        : reinterpret_cast<uint64_t>(&src[tid]);
  int producer, younger, flat_result, result;
  asm volatile("s_waitcnt vmcnt(0) lgkmcnt(0)\n"
               "global_load_dword %[producer], %[global_address], off\n"
               ".rept %c[younger_loads]\n"
               "global_load_dword %[younger], %[global_address], off\n"
               ".endr\n"
               "flat_load_dword %[flat_result], %[flat_address]\n"
               "s_waitcnt vmcnt(%c[vmcnt])\n"
               "v_mov_b32 %[result], %[producer]\n"
               "s_waitcnt vmcnt(0) lgkmcnt(0)\n"
               : [producer] "=&v"(producer), [younger] "=&v"(younger),
                 [flat_result] "=&v"(flat_result), [result] "=&v"(result)
               : [global_address] "v"(&src[tid]), [flat_address] "v"(flat_address),
                 [younger_loads] "n"(PriorLoads - 1),
                 [vmcnt] "n"(WaitForVmem ? 0 : kFlatVmcntNoWait)
               : "memory");
  dst[tid] = result;
}

TEST_F(Gfx950RaceTest, flat_global_advances_lgkmcnt_at_capacity) {
  flat_after_lgkmcnt_loads_kernel<false, false><<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_global_below_lgkmcnt_capacity_race) {
  flat_after_lgkmcnt_loads_kernel<false, false, kCdnaLgkmcntCapacity - 1>
      <<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLgkmcntBelowCapacityRaceExpectation);
}

TEST_F(Gfx950RaceTest, flat_global_full_lgkmcnt_waited) {
  flat_after_lgkmcnt_loads_kernel<false, true><<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_lds_advances_lgkmcnt_at_capacity) {
  flat_after_lgkmcnt_loads_kernel<true, false><<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_lds_advances_vmcnt_at_capacity) {
  flat_after_vmcnt_loads_kernel<true, false><<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_lds_below_vmcnt_capacity_race) {
  flat_after_vmcnt_loads_kernel<true, false, kCdnaVmcntCapacity - 1>
      <<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kVmcntBelowCapacityRaceExpectation);
}

TEST_F(Gfx950RaceTest, flat_lds_full_vmcnt_waited) {
  flat_after_vmcnt_loads_kernel<true, true><<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, flat_global_advances_vmcnt_at_capacity) {
  flat_after_vmcnt_loads_kernel<false, false><<<1, 64>>>(allocWithData<int>(64), alloc<int>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

// --- SGPR waitcnt ---

__global__ void sgpr_no_race_kernel(const int *src, int *dst) {
  int val;
  asm volatile(
      "s_load_dword %0, %1, 0x0\n"
      "s_waitcnt lgkmcnt(0)\n"
      "s_add_u32 %0, %0, 1\n"
      : "=s"(val) : "s"(src)
  );
  dst[threadIdx.x] = val;
}

static constexpr RaceExpectation kSgprWaitcntRaceExpectation{
    .kernel = "sgpr_race_kernel",
    .type = "SGPR",
    .wave = 0,
    .producer = "s_load_dword",
    .consumer = "s_add_u32",
};

__global__ void sgpr_race_kernel(const int *src, int *dst) {
  int val;
  asm volatile(
      "s_load_dword %0, %1, 0x0\n"
      // BUG: missing s_waitcnt lgkmcnt(0).
      "s_add_u32 %0, %0, 1\n"
      : "=s"(val) : "s"(src)
  );
  dst[threadIdx.x] = val;
}

TEST_F(Gfx950RaceTest, sgpr_waitcnt) {
  auto *src = allocWithData<int>(64), *dst = alloc<int>(64);
  sgpr_no_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, sgpr_waitcnt_race) {
  auto *src = allocWithData<int>(64), *dst = alloc<int>(64);
  sgpr_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectReadModifyWriteAndLaterUse(kSgprWaitcntRaceExpectation, "v_mov_b32");
}

// --- SGPR write-after-write ---

__global__ void sgpr_waw_load_then_mov_kernel(const int *src, int *dst) {
  int val;
  asm volatile(
      "s_load_dword %0, %1, 0x0\n"
      "s_waitcnt lgkmcnt(0)\n"
      "s_mov_b32 %0, 7\n"
      : "=&s"(val) : "s"(src) : "memory"
  );
  dst[threadIdx.x] = val;
}

static constexpr RaceExpectation kSgprWawLoadThenMovExpectation{
    .kernel = "sgpr_waw_load_then_mov_race_kernel",
    .type = "SGPR",
    .access = "write",
    .wave = 0,
    .producer = "s_load_dword",
    .consumer = "s_mov_b32",
};

__global__ void sgpr_waw_load_then_mov_race_kernel(const int *src, int *dst) {
  int val;
  asm volatile(
      "s_load_dword %0, %1, 0x0\n"
      // BUG: no wait before a scalar instruction overwrites the load destination.
      "s_mov_b32 %0, 7\n"
      : "=&s"(val) : "s"(src)
  );
  asm volatile("s_waitcnt lgkmcnt(0)\n" ::: "memory");
  dst[threadIdx.x] = val;
}

static constexpr RaceExpectation kSgprWawLoadThenLoadExpectation{
    .kernel = "sgpr_waw_load_then_load_race_kernel",
    .type = "SGPR",
    .access = "write",
    .wave = 0,
    .producer = "s_load_dword",
    .consumer = "s_load_dword",
};

__global__ void sgpr_waw_load_then_load_kernel(const int *src0, const int *src1, int *dst) {
  int val;
  asm volatile(
      "s_load_dword %0, %1, 0x0\n"
      "s_waitcnt lgkmcnt(0)\n"
      "s_load_dword %0, %2, 0x0\n"
      : "=&s"(val) : "s"(src0), "s"(src1) : "memory"
  );
  asm volatile("s_waitcnt lgkmcnt(0)\n" ::: "memory");
  dst[threadIdx.x] = val;
}

__global__ void sgpr_waw_load_then_load_race_kernel(const int *src0, const int *src1, int *dst) {
  int val;
  asm volatile(
      "s_load_dword %0, %1, 0x0\n"
      // BUG: scalar-memory reads can return out of order.
      "s_load_dword %0, %2, 0x0\n"
      : "=&s"(val) : "s"(src0), "s"(src1)
  );
  asm volatile("s_waitcnt lgkmcnt(0)\n" ::: "memory");
  dst[threadIdx.x] = val;
}

TEST_F(Gfx950RaceTest, sgpr_waw_load_then_mov) {
  auto *src = allocWithData<int>(64), *dst = alloc<int>(64);
  sgpr_waw_load_then_mov_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, sgpr_waw_load_then_mov_race) {
  auto *src = allocWithData<int>(64), *dst = alloc<int>(64);
  sgpr_waw_load_then_mov_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kSgprWawLoadThenMovExpectation);
}

TEST_F(Gfx950RaceTest, sgpr_waw_load_then_load) {
  auto *src0 = allocWithData<int>(64), *src1 = allocWithData<int>(64);
  auto *dst = alloc<int>(64);
  sgpr_waw_load_then_load_kernel<<<1, 64>>>(src0, src1, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, sgpr_waw_load_then_load_race) {
  auto *src0 = allocWithData<int>(64), *src1 = allocWithData<int>(64);
  auto *dst = alloc<int>(64);
  sgpr_waw_load_then_load_race_kernel<<<1, 64>>>(src0, src1, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kSgprWawLoadThenLoadExpectation);
}

// --- LDS cross-wave ---

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void lds_cross_wave_safe_kernel(int *out) {
  __shared__ int lds[128];
  int tid = threadIdx.x;
  lds[tid] = tid + 100;
  __syncthreads();
  out[tid] = lds[(tid + 64) % 128];
}

static constexpr RaceExpectation kLdsCrossWaveRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .wave = 0,
    .producer = "ds_write_b32",
    .consumer = "ds_read_b32",
};

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void lds_cross_wave_race_kernel(int *out) {
  __shared__ int lds[128];
  int tid = threadIdx.x;
  int gid = blockIdx.x * blockDim.x + tid;
  lds[tid] = tid + 100;
  // BUG: no __syncthreads() before cross-wave read.
  if (blockIdx.x == 3)
    out[gid] = lds[(tid + 1) % 128];
  else
    out[gid] = lds[tid];
}

TEST_F(Gfx950RaceTest, lds_cross_wave) {
  lds_cross_wave_safe_kernel<<<1, 128>>>(alloc<int>(128));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, lds_cross_wave_race) {
  lds_cross_wave_race_kernel<<<5, 128>>>(alloc<int>(5 * 128));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLdsCrossWaveRaceExpectation);
}

// Only one lane per wave writes, so this isolates cross-wave WAW from
// overlapping lanes within one instruction. The final barrier orders the
// read after both writes; it cannot order the two writes against each other.
template <bool OrderWrites>
__attribute__((amdgpu_flat_work_group_size(128, 128))) __global__ void
lds_cross_wave_waw_kernel(unsigned *out, unsigned second_value) {
  __shared__ volatile unsigned value;
  if (threadIdx.x == 0)
    value = 7;
  if constexpr (OrderWrites)
    __syncthreads();
  if (threadIdx.x == 64)
    value = second_value;
  __syncthreads();
  if (threadIdx.x == 0)
    *out = value;
}

static constexpr RaceExpectation kLdsCrossWaveWawExpectation{
    .kernel = "lds_cross_wave_waw_kernel",
    .type = "LDS",
    .access = "write",
    .lane = 0,
    .producer = "flat_store_dword",
    .consumer = "flat_store_dword",
};

TEST_F(Gfx950RaceTest, lds_cross_wave_waw_race) {
  auto *out = allocFilled<unsigned>(1, 0);
  lds_cross_wave_waw_kernel<true><<<1, 128>>>(out, 8);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, std::vector<unsigned>{8});

  lds_cross_wave_waw_kernel<false><<<1, 128>>>(out, 8);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLdsCrossWaveWawExpectation);
}

TEST_F(Gfx950RaceTest, lds_cross_wave_waw_same_value_race) {
  auto *out = allocFilled<unsigned>(1, 0);
  lds_cross_wave_waw_kernel<false><<<1, 128>>>(out, 7);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // This is a false positive: both writes store 7, and the only read follows
  // a barrier, so write order cannot change the result. TODO: suppress this
  // report with value-aware WAW filtering and change this to ExpectNoRace().
  ExpectRace(kLdsCrossWaveWawExpectation);
  ExpectValues(out, std::vector<unsigned>{7});
}

// --- LDS same-wave instruction ordering ---

__attribute__((amdgpu_flat_work_group_size(64, 64)))
__global__ void lds_same_wave_write_read_order_kernel(uint32_t *out) {
  uint32_t lane = threadIdx.x;
  uint32_t read_lane = (lane + 1) & 63;
  uint32_t value = lane + 1;
  uint32_t observed;
  asm volatile(
      "ds_write_b8 %1, %2\n"
      "ds_read_u8 %0, %3\n"
      "s_waitcnt lgkmcnt(0)\n"
      : "=&v"(observed)
      : "v"(lane), "v"(value), "v"(read_lane)
      : "memory"
  );
  out[lane] = observed;
}

__attribute__((amdgpu_flat_work_group_size(64, 64)))
__global__ void lds_same_wave_read_write_order_kernel(uint32_t *out) {
  uint32_t lane = threadIdx.x;
  uint32_t read_lane = (lane + 1) & 63;
  uint32_t old_value = lane + 1;
  uint32_t new_value = old_value ^ 0xff;
  uint32_t observed_old;
  uint32_t observed_new;

  // Establish the old value, then test that the following same-wave DS read
  // completes logically before the later DS write to the overlapping bytes.
  asm volatile(
      "ds_write_b8 %0, %1\n"
      "s_waitcnt lgkmcnt(0)\n"
      :
      : "v"(lane), "v"(old_value)
      : "memory"
  );
  asm volatile(
      "ds_read_u8 %0, %2\n"
      "ds_write_b8 %1, %3\n"
      "s_waitcnt lgkmcnt(0)\n"
      : "=&v"(observed_old)
      : "v"(lane), "v"(read_lane), "v"(new_value)
      : "memory"
  );
  asm volatile(
      "ds_read_u8 %0, %1\n"
      "s_waitcnt lgkmcnt(0)\n"
      : "=v"(observed_new)
      : "v"(lane)
      : "memory"
  );

  out[2 * lane] = observed_old;
  out[2 * lane + 1] = observed_new;
}

TEST_F(Gfx950RaceTest, lds_same_wave_order) {
  auto *write_read_out = alloc<uint32_t>(64);
  lds_same_wave_write_read_order_kernel<<<1, 64, 64>>>(write_read_out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();

  std::vector<uint32_t> write_read_host(64);
  RACE_HIP_CHECK(hipMemcpy(write_read_host.data(), write_read_out,
                  write_read_host.size() * sizeof(uint32_t), hipMemcpyDeviceToHost));
  for (uint32_t lane = 0; lane < write_read_host.size(); ++lane)
    EXPECT_EQ(write_read_host[lane], ((lane + 1) & 63) + 1);

  auto *read_write_out = alloc<uint32_t>(128);
  lds_same_wave_read_write_order_kernel<<<1, 64, 64>>>(read_write_out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();

  std::vector<uint32_t> read_write_host(128);
  RACE_HIP_CHECK(hipMemcpy(read_write_host.data(), read_write_out,
                  read_write_host.size() * sizeof(uint32_t), hipMemcpyDeviceToHost));
  for (uint32_t lane = 0; lane < 64; ++lane) {
    EXPECT_EQ(read_write_host[2 * lane], ((lane + 1) & 63) + 1);
    EXPECT_EQ(read_write_host[2 * lane + 1], (lane + 1) ^ 0xff);
  }
  ExpectNoRace();
}

// --- Global-to-LDS buffer ---
// These kernels use buffer_load_dword with the LDS flag to load data from
// global memory directly into LDS (bypassing VGPRs). Designed for 128-thread
// workgroups (2 waves of 64). Each wave sets M0 to its LDS region offset and
// uses soffset for its global byte offset within the workgroup's buffer slice.

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void buffer_load_lds_kernel(const int *src, int *out) {
  __shared__ int lds[128];
  int tid = threadIdx.x;
  int lane = tid % 64;
  int wave = tid / 64;
  lds[tid] = -1;
  __syncthreads();

  const int *wg_src = src + blockIdx.x * blockDim.x;
  uintptr_t base = reinterpret_cast<uintptr_t>(wg_src);
  unsigned w0 = static_cast<unsigned>(base);
  unsigned w1 = static_cast<unsigned>(base >> 32) & 0xFFFFu;
  unsigned w2 = 128 * sizeof(int);
  unsigned w3 = (4u) | (7u << 12) | (4u << 15);

  unsigned wave_byte_offset =
      __builtin_amdgcn_readfirstlane(wave * 64 * sizeof(int));
  asm volatile(
      "s_mov_b32 s12, %0\n"
      "s_mov_b32 s13, %1\n"
      "s_mov_b32 s14, %2\n"
      "s_mov_b32 s15, %3\n"
      "s_mov_b32 m0, %5\n"
      "buffer_load_dword %4, s[12:15], %6 offen lds\n"
      "s_waitcnt vmcnt(0)\n"
      :
      : "s"(w0), "s"(w1), "s"(w2), "s"(w3),
        "v"(lane * 4), "s"(wave_byte_offset), "s"(wave_byte_offset)
      : "s12", "s13", "s14", "s15", "memory"
  );

  __syncthreads();
  int gid = blockIdx.x * blockDim.x + tid;
  out[gid] = lds[tid];
}

static constexpr RaceExpectation kGlobalToLdsBufferRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .wave = 0,
    .lane = 0,
    .producer = "buffer_load_dword",
    .between = "s_waitcnt",
    .consumer = "ds_read_b32",
};

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void buffer_load_lds_race_kernel(const int *src, int *out) {
  int tid = threadIdx.x;
  int lane = tid % 64;
  int wave = tid / 64;

  const int *wg_src = src + blockIdx.x * blockDim.x;
  uintptr_t base = reinterpret_cast<uintptr_t>(wg_src);
  unsigned w0 = static_cast<unsigned>(base);
  unsigned w1 = static_cast<unsigned>(base >> 32) & 0xFFFFu;
  unsigned w2 = 128 * sizeof(int);
  unsigned w3 = (4u) | (7u << 12) | (4u << 15);

  unsigned wave_byte_offset =
      __builtin_amdgcn_readfirstlane(wave * 64 * sizeof(int));
  asm volatile(
      "s_mov_b32 s12, %0\n"
      "s_mov_b32 s13, %1\n"
      "s_mov_b32 s14, %2\n"
      "s_mov_b32 s15, %3\n"
      "s_mov_b32 m0, %5\n"
      "buffer_load_dword %4, s[12:15], %6 offen lds\n"
      "s_waitcnt vmcnt(3)\n"
      "s_waitcnt vmcnt(2)\n"
      "s_waitcnt vmcnt(1)\n"
      // BUG: missing s_waitcnt vmcnt(0).
      :
      : "s"(w0), "s"(w1), "s"(w2), "s"(w3),
        "v"(lane * 4), "s"(wave_byte_offset), "s"(wave_byte_offset)
      : "s12", "s13", "s14", "s15", "memory"
  );

  int val;
  asm volatile(
      "ds_read_b32 %0, %1\n"
      "s_waitcnt lgkmcnt(0)\n"
      : "=v"(val) : "v"(tid * 4)
  );
  int gid = blockIdx.x * blockDim.x + tid;
  out[gid] = val;
}

TEST_F(Gfx950RaceTest, global_to_lds_buffer) {
  constexpr int N = 3 * 128;
  auto *src = allocWithData<int>(N), *out = alloc<int>(N);
  buffer_load_lds_kernel<<<3, 128>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();

  std::vector<int> h_src(N), h_out(N);
  for (int i = 0; i < N; ++i) h_src[i] = i;
  RACE_HIP_CHECK(hipMemcpy(h_out.data(), out, N * sizeof(int), hipMemcpyDeviceToHost));
  int errors = 0;
  for (int i = 0; i < N; ++i)
    if (h_out[i] != h_src[i] && errors++ < 5)
      fprintf(stderr, "MISMATCH [%d]: got %d, expected %d\n",
              i, h_out[i], h_src[i]);
  EXPECT_EQ(errors, 0) << errors << "/" << N << " mismatches";
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_to_lds_buffer_race) {
  // The assembly addresses 128 dwords (512 bytes) from LDS offset zero.
  // It has no C++ LDS accesses, so the launch must reserve the backing storage.
  buffer_load_lds_race_kernel<<<3, 128, 128 * sizeof(int)>>>(alloc<int>(384), alloc<int>(384));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kGlobalToLdsBufferRaceExpectation);
}

// --- Wide GLOBAL loads to LDS ---

// Keep the load, wait and LDS read in one asm block so the compiler cannot
// insert a wait into the missing-wait case. Each lane owns a 16-byte LDS slot;
// read its last loaded dword to check the end of each x3/x4 payload.
// Cross-wave cases always wait for their own loads; the unsafe variant omits
// the barrier needed before reading the other wave's LDS writes.
template <unsigned Dwords, bool CrossWave, bool Synchronized>
__global__ void wide_global_to_lds_kernel(const unsigned *src, unsigned *out) {
  const unsigned tid = threadIdx.x;
  const unsigned wave_base = __builtin_amdgcn_readfirstlane((tid / 64) * 64 * 16);
  const unsigned read_tid = CrossWave ? tid ^ 64u : tid;
  unsigned value, saved_m0;
  asm volatile(
      "s_mov_b32 %[saved_m0], m0\n"
      "s_mov_b32 m0, %[wave_base]\n"
      "global_load_lds_dwordx%c[dwords] %[source], off\n"
      "s_waitcnt vmcnt(%c[vmcnt])\n"
      ".if %c[barrier]\n"
      "s_barrier\n"
      ".endif\n"
      "ds_read_b32 %[value], %[lds_address]\n"
      "s_waitcnt vmcnt(0) lgkmcnt(0)\n"
      "s_mov_b32 m0, %[saved_m0]\n"
      : [value] "=&v"(value), [saved_m0] "=&s"(saved_m0)
      : [source] "v"(src + tid * 4), [wave_base] "s"(wave_base),
        [lds_address] "v"(read_tid * 16 + (Dwords - 1) * 4), [dwords] "n"(Dwords),
        [vmcnt] "n"(Synchronized || CrossWave ? 0 : 1), [barrier] "n"(Synchronized && CrossWave)
      : "memory");
  out[tid] = value;
}

template <unsigned Dwords, bool CrossWave, bool Synchronized> void check_wide_global_to_lds() {
  constexpr unsigned lanes = CrossWave ? 128 : 64;
  std::vector<unsigned> input(lanes * 4), result(lanes);
  for (unsigned i = 0; i < input.size(); ++i)
    input[i] = 17 + i;
  unsigned *src = nullptr, *out = nullptr;
  RACE_HIP_CHECK(hipMalloc(&src, input.size() * sizeof(unsigned)));
  RACE_HIP_CHECK(hipMalloc(&out, result.size() * sizeof(unsigned)));
  RACE_HIP_CHECK(
      hipMemcpy(src, input.data(), input.size() * sizeof(unsigned), hipMemcpyHostToDevice));
  // Inline assembly uses LDS directly, so the launch reserves its storage.
  wide_global_to_lds_kernel<Dwords, CrossWave, Synchronized><<<1, lanes, lanes * 16>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  RACE_HIP_CHECK(hipDeviceSynchronize());
  if constexpr (Synchronized) {
    RACE_HIP_CHECK(
        hipMemcpy(result.data(), out, result.size() * sizeof(unsigned), hipMemcpyDeviceToHost));
    for (unsigned tid = 0; tid < lanes; ++tid) {
      const unsigned read_tid = CrossWave ? tid ^ 64u : tid;
      EXPECT_EQ(result[tid], input[read_tid * 4 + Dwords - 1]) << tid;
    }
  }
  RACE_HIP_CHECK(hipFree(out));
  RACE_HIP_CHECK(hipFree(src));
}

static constexpr RaceExpectation kGlobalToLdsDwordx3Race{
    .kernel = "wide_global_to_lds_kernel",
    .type = "LDS",
    .access = "read",
    .producer = "global_load_lds_dwordx3",
    .consumer = "ds_read_b32",
};

static constexpr RaceExpectation kGlobalToLdsDwordx4Race{
    .kernel = "wide_global_to_lds_kernel",
    .type = "LDS",
    .access = "read",
    .producer = "global_load_lds_dwordx4",
    .consumer = "ds_read_b32",
};

TEST_F(Gfx950RaceTest, global_to_lds_dwordx3) {
  ASSERT_NO_FATAL_FAILURE((check_wide_global_to_lds<3, false, true>()));
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_to_lds_dwordx3_race) {
  ASSERT_NO_FATAL_FAILURE((check_wide_global_to_lds<3, false, false>()));
  ExpectRace(kGlobalToLdsDwordx3Race);
}

TEST_F(Gfx950RaceTest, global_to_lds_dwordx4) {
  ASSERT_NO_FATAL_FAILURE((check_wide_global_to_lds<4, false, true>()));
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_to_lds_dwordx4_race) {
  ASSERT_NO_FATAL_FAILURE((check_wide_global_to_lds<4, false, false>()));
  ExpectRace(kGlobalToLdsDwordx4Race);
}

TEST_F(Gfx950RaceTest, global_to_lds_dwordx4_cross_wave) {
  ASSERT_NO_FATAL_FAILURE((check_wide_global_to_lds<4, true, true>()));
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_to_lds_dwordx4_cross_wave_race) {
  ASSERT_NO_FATAL_FAILURE((check_wide_global_to_lds<4, true, false>()));
  ExpectRace(kGlobalToLdsDwordx4Race);
}

// --- Direct-to-LDS loads: element widths, lanes and ordering ---
//
// As the simulator executes it on gfx950, a load with an LDS destination
// writes one dword per active lane, at M0 + 4 * lane of the workgroup's LDS,
// and completes on vmcnt. The byte load writes its zero-extended value as a
// whole dword. The detector requires the producer's vmcnt wait before a read
// of those bytes and, for a reader in another wave, a barrier after it.

constexpr int kDtlLanes = 64; // gfx950 runs wave64.
constexpr unsigned kDtlTileBytes = kDtlLanes * sizeof(unsigned);
constexpr unsigned kDtlUnwritten = 0xdeadbeefu;

/// A source whose elements differ in every byte from their neighbours' low
/// byte, so a byte load and a dword load return different values.
std::vector<unsigned> dtlSource() {
  std::vector<unsigned> values(kDtlLanes);
  for (int index = 0; index < kDtlLanes; ++index)
    values[index] = 0xabcdef00u | static_cast<unsigned>(index + 100);
  return values;
}

/// `values`, each reduced to its low byte: what a byte load returns.
std::vector<unsigned> lowBytes(std::vector<unsigned> values) {
  for (unsigned &value : values)
    value &= 0xffu;
  return values;
}

/// Copy `host` into the device allocation `device`.
void upload(unsigned *device, const std::vector<unsigned> &host) {
  RACE_HIP_CHECK(
      hipMemcpy(device, host.data(), host.size() * sizeof(unsigned), hipMemcpyHostToDevice));
}

static constexpr RaceExpectation kGlobalToLdsDwordRace{
    .kernel = "global_to_lds_same_wave_kernel",
    .type = "LDS",
    .access = "read",
    .producer = "global_load_lds_dword",
    .consumer = "ds_read_b32",
};

static constexpr RaceExpectation kGlobalToLdsUbyteRace{
    .kernel = "global_to_lds_same_wave_kernel",
    .type = "LDS",
    .access = "read",
    .producer = "global_load_lds_ubyte",
    .consumer = "ds_read_b32",
};

TEST_F(Gfx950RaceTest, global_to_lds_dword) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_same_wave_kernel<LdsLoad::Dword, true><<<1, kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, dtlSource());
}

TEST_F(Gfx950RaceTest, global_to_lds_dword_race) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_same_wave_kernel<LdsLoad::Dword, false><<<1, kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kGlobalToLdsDwordRace);
}

TEST_F(Gfx950RaceTest, global_to_lds_ubyte) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_same_wave_kernel<LdsLoad::Ubyte, true><<<1, kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, lowBytes(dtlSource()));
}

TEST_F(Gfx950RaceTest, global_to_lds_ubyte_race) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_same_wave_kernel<LdsLoad::Ubyte, false><<<1, kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kGlobalToLdsUbyteRace);
}

/// Wave 0 loads `src[lane]` into LDS dword `lane` with a buffer load to LDS,
/// then waits on vmcnt if `Wait`. M0, the LDS base of the load, is restored.
template <bool Wait> __device__ __forceinline__ void bufferLoadToLds(const unsigned *src) {
  const uintptr_t base = reinterpret_cast<uintptr_t>(src);
  // A raw buffer resource over the source array, in the gfx950 resource
  // layout, with the words buffer_load_lds_kernel above uses: the base
  // address (low word, then the high bits with no stride), the size in
  // bytes, and the format word of a one-component 32-bit buffer:
  // destination select X (4) in bits [2:0], a number format (7) in bits
  // [14:12] and the 32-bit data format (4) from bit 15.
  const unsigned w0 = static_cast<unsigned>(base);
  const unsigned w1 = static_cast<unsigned>(base >> 32) & 0xFFFFu;
  const unsigned w2 = kDtlTileBytes;
  const unsigned w3 = (4u) | (7u << 12) | (4u << 15);
  unsigned saved_m0;
  asm volatile("s_mov_b32 %[saved_m0], m0\n"
               "s_mov_b32 s12, %[w0]\n"
               "s_mov_b32 s13, %[w1]\n"
               "s_mov_b32 s14, %[w2]\n"
               "s_mov_b32 s15, %[w3]\n"
               "s_mov_b32 m0, 0\n"
               "buffer_load_dword %[offset], s[12:15], 0 offen lds\n"
               ".if %c[wait]\n"
               "s_waitcnt vmcnt(0)\n"
               ".endif\n"
               "s_mov_b32 m0, %[saved_m0]\n"
               : [saved_m0] "=&s"(saved_m0)
               : [w0] "s"(w0), [w1] "s"(w1), [w2] "s"(w2), [w3] "s"(w3),
                 [offset] "v"((threadIdx.x % kDtlLanes) * 4), [wait] "n"(Wait)
               : "s12", "s13", "s14", "s15", "memory");
}

/// Read LDS dword `slot` and wait for it.
__device__ __forceinline__ unsigned dtlRead(unsigned slot) {
  unsigned value;
  asm volatile("ds_read_b32 %[value], %[address]\n"
               "s_waitcnt lgkmcnt(0)\n"
               : [value] "=&v"(value)
               : [address] "v"(slot * 4)
               : "memory");
  return value;
}

__device__ __forceinline__ void dtlBarrier() { asm volatile("s_barrier" ::: "memory"); }

// Wave 0 loads the tile with a buffer load to LDS and wave 1 reads it. Wave 1
// may read only after wave 0's vmcnt wait and a barrier. The load, the
// barrier and the read are separate assembly blocks because each runs in a
// different set of waves; the race cases rely on the compiler adding no
// vmcnt wait between them, and fail if it does.
template <bool Wait, bool Barrier>
__attribute__((amdgpu_flat_work_group_size(2 * kDtlLanes, 2 * kDtlLanes))) __global__ void
buffer_load_lds_cross_wave_kernel(const unsigned *src, unsigned *out) {
  const unsigned wave = __builtin_amdgcn_readfirstlane(threadIdx.x / kDtlLanes);
  const unsigned lane = threadIdx.x % kDtlLanes;
  if (wave == 0)
    bufferLoadToLds<Wait>(src);
  if constexpr (Barrier)
    dtlBarrier();
  if (wave == 1)
    out[lane] = dtlRead(lane);
  // Wave 0 leaves with nothing in flight in every variant.
  asm volatile("s_waitcnt vmcnt(0)" ::: "memory");
}

static constexpr RaceExpectation kBufferLoadLdsThenReadRace{
    .kernel = "buffer_load_lds_cross_wave_kernel",
    .type = "LDS",
    .access = "read",
    .wave = 1,
    .producer = "buffer_load_dword",
    .consumer = "ds_read_b32",
};

TEST_F(Gfx950RaceTest, global_to_lds_buffer_cross_wave) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  buffer_load_lds_cross_wave_kernel<true, true><<<1, 2 * kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  ExpectValues(out, dtlSource());
}

TEST_F(Gfx950RaceTest, global_to_lds_buffer_cross_wave_no_barrier_race) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  buffer_load_lds_cross_wave_kernel<true, false><<<1, 2 * kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Without a barrier the waves run in either order, so the race may be
  // reported in either direction.
  ExpectAnyRace({kBufferLoadLdsThenReadRace,
                 {.kernel = "buffer_load_lds_cross_wave_kernel",
                  .type = "LDS",
                  .access = "write",
                  .wave = 0,
                  .producer = "ds_read_b32",
                  .consumer = "buffer_load_dword"}});
}

TEST_F(Gfx950RaceTest, global_to_lds_buffer_cross_wave_no_vmcnt_race) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  buffer_load_lds_cross_wave_kernel<false, true><<<1, 2 * kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kBufferLoadLdsThenReadRace);
}

// Only the even lanes of wave 0 execute the load, so only the even dwords of
// the tile are written. Meanwhile, with no barrier, the odd lanes of wave 1
// store to and read back their own odd dwords: those are not the load's
// bytes. After wave 0's wait and a barrier, wave 1 reads the even dwords.
__attribute__((amdgpu_flat_work_group_size(2 * kDtlLanes, 2 * kDtlLanes))) __global__ void
global_to_lds_masked_lanes_kernel(const unsigned *src, unsigned *gaps, unsigned *data) {
  const unsigned wave = __builtin_amdgcn_readfirstlane(threadIdx.x / kDtlLanes);
  const unsigned lane = threadIdx.x % kDtlLanes;
  if (wave == 0) {
    // One block, so M0 and EXEC hold what the load needs when it issues: the
    // load runs with only the even lanes in EXEC.
    constexpr uint64_t kEvenLanes = 0x5555555555555555ull;
    unsigned saved_m0;
    uint64_t saved_exec;
    asm volatile("s_mov_b32 %[saved_m0], m0\n"
                 "s_mov_b32 m0, 0\n"
                 "s_mov_b64 %[saved_exec], exec\n"
                 "s_mov_b64 exec, %[even]\n"
                 "global_load_lds_dword %[source], off\n"
                 "s_mov_b64 exec, %[saved_exec]\n"
                 "s_waitcnt vmcnt(0)\n"
                 "s_mov_b32 m0, %[saved_m0]\n"
                 : [saved_m0] "=&s"(saved_m0), [saved_exec] "=&s"(saved_exec)
                 : [even] "s"(kEvenLanes), [source] "v"(src + lane)
                 : "memory");
  } else if (lane % 2 == 1) {
    asm volatile("ds_write_b32 %[address], %[value]\n"
                 "s_waitcnt lgkmcnt(0)\n"
                 :
                 : [address] "v"(lane * 4), [value] "v"(kDtlUnwritten)
                 : "memory");
    gaps[lane] = dtlRead(lane);
  }
  dtlBarrier();
  if (wave == 1)
    data[lane] = dtlRead(lane & ~1u);
}

TEST_F(Gfx950RaceTest, global_to_lds_masked_lanes) {
  auto *src = alloc<unsigned>(kDtlLanes);
  auto *gaps = allocFilled<unsigned>(kDtlLanes, 0), *data = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_masked_lanes_kernel<<<1, 2 * kDtlLanes, kDtlTileBytes>>>(src, gaps, data);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  const std::vector<unsigned> source = dtlSource();
  std::vector<unsigned> expected_gaps(kDtlLanes), expected_data(kDtlLanes);
  for (int lane = 0; lane < kDtlLanes; ++lane) {
    expected_gaps[lane] = lane % 2 == 1 ? kDtlUnwritten : 0; // Even lanes store nothing.
    expected_data[lane] = source[lane & ~1];
  }
  ExpectValues(gaps, expected_gaps);
  ExpectValues(data, expected_data);
}

// A wave reads an LDS dword and then loads over it. The read completes on
// lgkmcnt and the load on vmcnt. As a conservative rule the detector reports
// the load until the wave waits on lgkmcnt for the read.
template <bool WaitForRead>
__global__ void global_to_lds_over_read_kernel(const unsigned *src, unsigned *out) {
  const unsigned tid = threadIdx.x;
  unsigned value, saved_m0;
  asm volatile("s_mov_b32 %[saved_m0], m0\n"
               "s_mov_b32 m0, 0\n"
               "ds_read_b32 %[value], %[lds_address]\n"
               ".if %c[wait]\n"
               "s_waitcnt lgkmcnt(0)\n"
               ".endif\n"
               "global_load_lds_dword %[source], off\n"
               "s_waitcnt vmcnt(0) lgkmcnt(0)\n"
               "s_mov_b32 m0, %[saved_m0]\n"
               : [value] "=&v"(value), [saved_m0] "=&s"(saved_m0)
               : [source] "v"(src + tid), [lds_address] "v"(tid * 4), [wait] "n"(WaitForRead)
               : "memory");
  out[tid] = value;
}

TEST_F(Gfx950RaceTest, global_to_lds_after_read_wait) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_over_read_kernel<true><<<1, kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_to_lds_over_pending_read_race) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_over_read_kernel<false><<<1, kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace({.kernel = "global_to_lds_over_read_kernel",
              .type = "LDS",
              .access = "write",
              .producer = "ds_read_b32",
              .consumer = "global_load_lds_dword"});
}

// Wave 1 reads the tile and waits for its read; wave 0 then loads over it.
// A barrier between the two orders the load after the other wave's read.
// Without it nothing does, and the waves run in either order.
template <bool Barrier>
__attribute__((amdgpu_flat_work_group_size(2 * kDtlLanes, 2 * kDtlLanes))) __global__ void
global_to_lds_over_other_wave_read_kernel(const unsigned *src, unsigned *out) {
  const unsigned wave = __builtin_amdgcn_readfirstlane(threadIdx.x / kDtlLanes);
  const unsigned lane = threadIdx.x % kDtlLanes;
  if (wave == 1)
    out[lane] = dtlRead(lane);
  if constexpr (Barrier)
    dtlBarrier();
  if (wave == 0) {
    unsigned saved_m0;
    asm volatile("s_mov_b32 %[saved_m0], m0\n"
                 "s_mov_b32 m0, 0\n"
                 "global_load_lds_dword %[source], off\n"
                 "s_waitcnt vmcnt(0)\n"
                 "s_mov_b32 m0, %[saved_m0]\n"
                 : [saved_m0] "=&s"(saved_m0)
                 : [source] "v"(src + lane)
                 : "memory");
  }
}

TEST_F(Gfx950RaceTest, global_to_lds_over_other_wave_read) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_over_other_wave_read_kernel<true><<<1, 2 * kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, global_to_lds_over_other_wave_read_race) {
  auto *src = alloc<unsigned>(kDtlLanes), *out = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_over_other_wave_read_kernel<false><<<1, 2 * kDtlLanes, kDtlTileBytes>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // The waves run in either order, so the race may be reported in either
  // direction.
  ExpectAnyRace({{.kernel = "global_to_lds_over_other_wave_read_kernel",
                  .type = "LDS",
                  .access = "write",
                  .wave = 0,
                  .producer = "ds_read_b32",
                  .consumer = "global_load_lds_dword"},
                 {.kernel = "global_to_lds_over_other_wave_read_kernel",
                  .type = "LDS",
                  .access = "read",
                  .wave = 1,
                  .producer = "global_load_lds_dword",
                  .consumer = "ds_read_b32"}});
}

// Both waves load into the same LDS dwords. Each waits for its own load, but
// no barrier orders one wave's load against the other's: an LDS write/write
// conflict, reported when LDS WAW checking is on.
__attribute__((amdgpu_flat_work_group_size(2 * kDtlLanes, 2 * kDtlLanes))) __global__ void
global_to_lds_two_waves_kernel(const unsigned *src) {
  const unsigned lane = threadIdx.x % kDtlLanes;
  unsigned saved_m0;
  asm volatile("s_mov_b32 %[saved_m0], m0\n"
               "s_mov_b32 m0, 0\n"
               "global_load_lds_dword %[source], off\n"
               "s_waitcnt vmcnt(0)\n"
               "s_mov_b32 m0, %[saved_m0]\n"
               "s_barrier\n"
               : [saved_m0] "=&s"(saved_m0)
               : [source] "v"(src + lane)
               : "memory");
}

TEST_F(Gfx950RaceTest, global_to_lds_two_waves_waw_race) {
  auto *src = alloc<unsigned>(kDtlLanes);
  upload(src, dtlSource());
  global_to_lds_two_waves_kernel<<<1, 2 * kDtlLanes, kDtlTileBytes>>>(src);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Whichever wave runs second reports, at the one load instruction.
  ExpectRace({.kernel = "global_to_lds_two_waves_kernel",
              .type = "LDS",
              .access = "write",
              .producer = "global_load_lds_dword",
              .consumer = "global_load_lds_dword"});
}

// --- Partial vmcnt ---

static constexpr RaceExpectation kPartialVmcntRaceExpectation{
    .kernel = "partial_vmcnt_kernel",
    .type = "VGPR",
    .wave = 0,
    .lane = 0,
    .producer = "global_load_dword",
    .between = "s_waitcnt",
    .consumer = "v_add_f32",
};

__global__ void partial_vmcnt_kernel(const float *src_a, const float *src_b,
                                     float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float a, b;
  asm volatile(
      "global_load_dword %0, %2, off\n"   // oldest (vmcnt event 0)
      "global_load_dword %1, %3, off\n"   // newest (vmcnt event 1)
      "s_waitcnt vmcnt(1)\n"              // drain oldest only
      : "=v"(a), "=v"(b)
      : "v"(&src_a[tid]), "v"(&src_b[tid])
  );
  // Reading b races (still pending). Reading a is safe.
  dst[tid] = a + b;
}

TEST_F(Gfx950RaceTest, partial_vmcnt_race) {
  partial_vmcnt_kernel<<<1, 64>>>(alloc<float>(64), alloc<float>(64),
                                   alloc<float>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kPartialVmcntRaceExpectation);
}

// --- Multiple race ---

static constexpr RaceExpectation kMultipleRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "global_load_dword",
    .consumer = "v_add_f32",
};

__global__ void two_races_kernel(const float *src_a, const float *src_b,
                                 float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float a, b;
  asm volatile(
      "global_load_dword %0, %2, off\n"
      "global_load_dword %1, %3, off\n"
      // No waitcnt at all.
      : "=v"(a), "=v"(b)
      : "v"(&src_a[tid]), "v"(&src_b[tid])
  );
  dst[tid] = a + b;
}

TEST_F(Gfx950RaceTest, multiple_race) {
  two_races_kernel<<<1, 64>>>(alloc<float>(64), alloc<float>(64),
                               alloc<float>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  // Both loads race against v_add_f32, but dedup by PC collapses them to 1.
  ExpectRace(kMultipleRaceExpectation);
}

// --- Multi-kernel ---

__global__ void clean_kernel_a(const float *src, float *dst) {
  dst[threadIdx.x] = src[threadIdx.x];
}

__global__ void clean_kernel_b(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  dst[tid] = src[tid] + 1.0f;
}

static constexpr RaceExpectation kMultiKernelRaceExpectation{
    .kernel = "racy_kernel",
    .type = "VGPR",
    .wave = 0,
    .lane = 0,
    .producer = "global_load_dword",
    .consumer = "global_store_dword",
};

__global__ void racy_kernel(const float *src, float *dst) {
  int tid = threadIdx.x;
  float val;
  asm volatile(
      "global_load_dword %0, %1, off\n"
      // No waitcnt.
      : "=v"(val) : "v"(&src[tid])
  );
  dst[tid] = val;
}

TEST_F(Gfx950RaceTest, multi_kernel) {
  auto *s = alloc<float>(1000), *d = alloc<float>(1000);
  clean_kernel_a<<<1, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  clean_kernel_b<<<3, 128>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  clean_kernel_a<<<5, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  clean_kernel_b<<<2, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, multi_kernel_race) {
  auto *s = alloc<float>(1000), *d = alloc<float>(1000);
  clean_kernel_a<<<1, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  clean_kernel_a<<<3, 128>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  racy_kernel<<<1, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  clean_kernel_a<<<5, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kMultiKernelRaceExpectation);
}

// --- Multi-workgroup ---

__global__ void multi_wg_clean_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  asm volatile(
      "global_load_dword %0, %1, off\n"
      "s_waitcnt vmcnt(0)\n"
      : "=v"(val) : "v"(&src[tid])
  );
  dst[tid] = val;
}

static constexpr RaceExpectation kMultiWorkgroupRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .wave = 0,
    .lane = 0,
    .producer = "global_load_dword",
    .consumer = "global_store_dword",
};

__global__ void multi_wg_race_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  asm volatile(
      "global_load_dword %0, %1, off\n"
      // No waitcnt.
      : "=v"(val) : "v"(&src[tid])
  );
  dst[tid] = val;
}

TEST_F(Gfx950RaceTest, multi_workgroup) {
  auto *s = alloc<float>(256), *d = alloc<float>(256);
  multi_wg_clean_kernel<<<4, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, multi_workgroup_race) {
  auto *s = alloc<float>(401 * 64), *d = alloc<float>(401 * 64);
  multi_wg_race_kernel<<<401, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kMultiWorkgroupRaceExpectation);
}

// --- Mixed counters ---

static constexpr RaceExpectation kMixedCountersRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "SGPR",
    .wave = 0,
    .producer = "s_load_dword",
    .between = "s_waitcnt",
    .consumer = "v_cvt_f32_i32",
};

__global__ void mixed_counters_kernel(const float *vsrc, const int *ssrc,
                                      float *dst) {
  int tid = threadIdx.x;
  float vval;
  int sval;
  asm volatile(
      "global_load_dword %0, %2, off\n"
      "s_load_dword %1, %3, 0x0\n"
      "s_waitcnt vmcnt(0)\n"   // drains global_load only
      // lgkmcnt not drained.
      : "=v"(vval), "=s"(sval)
      : "v"(&vsrc[tid]), "s"(ssrc)
  );
  dst[tid] = vval + static_cast<float>(sval);
}

TEST_F(Gfx950RaceTest, mixed_counters_race) {
  mixed_counters_kernel<<<1, 64>>>(alloc<float>(64), alloc<int>(64),
                                    alloc<float>(64));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kMixedCountersRaceExpectation);
}

// --- Stress: wavefront reuse ---

__global__ void stress_clean_a(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  dst[tid] = src[tid];
}

__global__ void stress_clean_b(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  dst[tid] = src[tid] + 1.0f;
}

static constexpr RaceExpectation kStressWavefrontReuseRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .wave = 0,
    .lane = 0,
    .producer = "global_load_dword",
    .consumer = "global_store_dword",
};

__global__ void stress_racy(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  asm volatile(
      "global_load_dword %0, %1, off\n"
      // No waitcnt.
      : "=v"(val) : "v"(&src[tid])
  );
  dst[tid] = val;
}

TEST_F(Gfx950RaceTest, stress_wavefront_reuse) {
  auto *s = alloc<float>(64000), *d = alloc<float>(64000);
  stress_clean_a<<<1000, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  stress_clean_b<<<1000, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, stress_wavefront_reuse_race) {
  auto *s = alloc<float>(64000), *d = alloc<float>(64000);
  stress_clean_a<<<1000, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  stress_racy<<<1000, 64>>>(s, d);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kStressWavefrontReuseRaceExpectation);
}

// --- EXEC mask ---
// 128 threads (2 waves). Only first 60 lanes per wave write to LDS.
// Wave 1 reads from wave 0's LDS region. With barrier = safe; without = race.

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void exec_mask_safe_kernel(int *out) {
  __shared__ int lds[128];
  int tid = threadIdx.x;
  if (tid % 64 < 60)
    lds[tid] = tid + 100;
  __syncthreads();
  if (tid >= 64)
    out[tid] = lds[tid - 64];
}

static constexpr RaceExpectation kExecMaskRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .wave = 1,
    .lane = 0,
    .producer = "ds_write_b32",
    .consumer = "ds_read_b32",
};

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void exec_mask_race_kernel(int *out) {
  __shared__ int lds[128];
  int tid = threadIdx.x;
  if (tid % 64 < 60)
    lds[tid] = tid + 100;
  // BUG: no barrier before cross-wave read.
  if (tid >= 64)
    out[tid] = lds[tid - 64];
}

TEST_F(Gfx950RaceTest, exec_mask) {
  exec_mask_safe_kernel<<<1, 128>>>(alloc<int>(128));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, exec_mask_race) {
  exec_mask_race_kernel<<<1, 128>>>(alloc<int>(128));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kExecMaskRaceExpectation);
}

// --- EXEC mask: same-wave vs cross-wave boundary ---
//
// 256 threads (4 waves of 64). All threads write lds[tid] = tid, barrier,
// then a subset of lanes overwrite lds[tid+32] = tid. Finally all threads
// read out[tid] = lds[tid].
//
// The conditional overwrite runs under a partial EXEC mask (the if-branch).
// The key variable is WHICH lanes are active:
//
//   lanes [0,32):  lds[tid+32] stays within the same wave (max target
//                  within wave is lds[63] for wave 0). No cross-wave write.
//
//   lanes [1,33):  lane 32 writes lds[tid+32] = lds[64], which is wave 1's
//                  region. One lane crosses the wave boundary.
//
// Synchronization between the overwrite and the read:
//
//   s_waitcnt lgkmcnt(0) — drains the wave's own pending LDS writes.
//       Sufficient for same-wave cross-lane dependencies (lane 0 writes
//       lds[32], lane 32 reads lds[32]). NOT sufficient for cross-wave
//       dependencies (wave 0 writes lds[64], wave 1 reads lds[64]).
//
//   s_barrier (__syncthreads) — synchronizes all waves in the workgroup.
//       Required for cross-wave dependencies.

__attribute__((amdgpu_flat_work_group_size(256, 256)))
__global__ void exec_mask_same_wave_kernel(int *out) {
  __shared__ int lds[256];
  int tid = threadIdx.x;
  lds[tid] = tid;
  __syncthreads();
  if (tid % 64 < 32)
    lds[(tid + 32) % 256] = tid;
  asm volatile("s_waitcnt lgkmcnt(0)\n" ::: "memory");
  out[tid] = lds[tid];
}

static constexpr RaceExpectation kExecMaskCrossWaveRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .wave = 1,
    .lane = 0,
    .producer = "ds_write_b32",
    .between = "s_waitcnt",
    .consumer = "ds_read_b32",
};

__attribute__((amdgpu_flat_work_group_size(256, 256)))
__global__ void exec_mask_cross_wave_race_kernel(int *out) {
  __shared__ int lds[256];
  int tid = threadIdx.x;
  lds[tid] = tid;
  __syncthreads();
  int lane = tid % 64;
  if (lane >= 1 && lane < 33 && tid + 32 < 256)
    lds[tid + 32] = tid;
  // lgkmcnt drain resolves same-wave deps but NOT cross-wave — race.
  asm volatile("s_waitcnt lgkmcnt(0)\n" ::: "memory");
  out[tid] = lds[tid];
}

__attribute__((amdgpu_flat_work_group_size(256, 256)))
__global__ void exec_mask_cross_wave_barrier_kernel(int *out) {
  __shared__ int lds[256];
  int tid = threadIdx.x;
  lds[tid] = tid;
  __syncthreads();
  int lane = tid % 64;
  if (lane >= 1 && lane < 33 && tid + 32 < 256)
    lds[tid + 32] = tid;
  // Full barrier resolves cross-wave deps — safe.
  __syncthreads();
  out[tid] = lds[tid];
}

// Host-side simulation of the LDS state for numerical validation.
static std::vector<int> simulate_exec_mask_lds(int n, int lo, int hi) {
  std::vector<int> lds(n);
  for (int i = 0; i < n; ++i) lds[i] = i;
  for (int i = 0; i < n; ++i) {
    int lane = i % 64;
    if (lane >= lo && lane < hi && i + 32 < n)
      lds[i + 32] = i;
  }
  return lds; // lds[tid] == expected out[tid]
}

TEST_F(Gfx950RaceTest, exec_mask_same_wave) {
  auto *out = alloc<int>(256);
  exec_mask_same_wave_kernel<<<1, 256>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();

  auto expected = simulate_exec_mask_lds(256, 0, 32);
  std::vector<int> h_out(256);
  RACE_HIP_CHECK(hipMemcpy(h_out.data(), out, 256 * sizeof(int), hipMemcpyDeviceToHost));
  int errors = 0;
  for (int i = 0; i < 256; ++i)
    if (h_out[i] != expected[i] && errors++ < 5)
      fprintf(stderr, "MISMATCH [%d]: got %d, expected %d\n",
              i, h_out[i], expected[i]);
  EXPECT_EQ(errors, 0) << errors << "/256 mismatches";
}

TEST_F(Gfx950RaceTest, exec_mask_cross_wave_race) {
  exec_mask_cross_wave_race_kernel<<<1, 256>>>(alloc<int>(256));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kExecMaskCrossWaveRaceExpectation);
}

TEST_F(Gfx950RaceTest, exec_mask_cross_wave) {
  auto *out = alloc<int>(256);
  exec_mask_cross_wave_barrier_kernel<<<1, 256>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();

  auto expected = simulate_exec_mask_lds(256, 1, 33);
  std::vector<int> h_out(256);
  RACE_HIP_CHECK(hipMemcpy(h_out.data(), out, 256 * sizeof(int), hipMemcpyDeviceToHost));
  int errors = 0;
  for (int i = 0; i < 256; ++i) {
    if (h_out[i] != expected[i]) {
      if (errors++ < 10)
        fprintf(stderr, "MISMATCH [%d]: got %d, expected %d\n",
                i, h_out[i], expected[i]);
    }
  }
  EXPECT_EQ(errors, 0) << errors << "/256 mismatches";
}

// --- LDS transpose ---
//
// 128 threads (2 waves of 64) swap data through LDS. Each thread writes its
// tid to lds[tid], then reads from the other wave's half: lds[(tid+64)%128].
// Wave 0 (tids 0-63) reads addresses 64-127, wave 1 (tids 64-127) reads
// addresses 0-63 — every read crosses the wave boundary.
//
// s_waitcnt lgkmcnt(0) drains this wave's own LDS writes but does NOT
// synchronize with the other wave. Only s_barrier guarantees that both
// waves have completed their writes before either wave reads.

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void lds_transpose_safe_kernel(int *out) {
  __shared__ int lds[128];
  int tid = threadIdx.x;
  int base = static_cast<int>(reinterpret_cast<uintptr_t>(lds) & 0xFFFF);
  int write_addr = base + tid * 4;
  int read_addr = base + ((tid + 64) % 128) * 4;
  int val;
  asm volatile(
      "ds_write_b32 %1, %2\n"
      "s_waitcnt lgkmcnt(0)\n"
      "s_barrier\n"
      "ds_read_b32 %0, %3\n"
      "s_waitcnt lgkmcnt(0)\n"
      : "=v"(val)
      : "v"(write_addr), "v"(tid), "v"(read_addr)
  );
  out[tid] = val;
}

static constexpr RaceExpectation kLdsTransposeRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .producer = "ds_write_b32",
    .consumer = "ds_read_b32",
};

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void lds_transpose_race_kernel(int *out) {
  __shared__ int lds[128];
  int tid = threadIdx.x;
  int base = static_cast<int>(reinterpret_cast<uintptr_t>(lds) & 0xFFFF);
  int write_addr = base + tid * 4;
  int read_addr = base + ((tid + 64) % 128) * 4;
  int val;
  asm volatile(
      "ds_write_b32 %1, %2\n"
      "s_waitcnt lgkmcnt(0)\n"
      // BUG: missing s_barrier — wave 0 reads wave 1's region before it's written.
      "ds_read_b32 %0, %3\n"
      "s_waitcnt lgkmcnt(0)\n"
      : "=v"(val)
      : "v"(write_addr), "v"(tid), "v"(read_addr)
  );
  out[tid] = val;
}

TEST_F(Gfx950RaceTest, lds_transpose) {
  auto *out = alloc<int>(128);
  lds_transpose_safe_kernel<<<1, 128>>>(out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();

  std::vector<int> h_out(128);
  RACE_HIP_CHECK(hipMemcpy(h_out.data(), out, 128 * sizeof(int), hipMemcpyDeviceToHost));
  int errors = 0;
  for (int i = 0; i < 128; ++i)
    if (h_out[i] != (i + 64) % 128 && errors++ < 5)
      fprintf(stderr, "MISMATCH [%d]: got %d, expected %d\n",
              i, h_out[i], (i + 64) % 128);
  EXPECT_EQ(errors, 0) << errors << "/128 mismatches";
}

TEST_F(Gfx950RaceTest, lds_transpose_race) {
  lds_transpose_race_kernel<<<1, 128>>>(alloc<int>(128));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kLdsTransposeRaceExpectation);
}

// --- Dual-offset LDS ---
// ds_write2_b32 writes two dwords per lane to LDS at two offsets.
// Cross-wave read without barrier = race; with barrier = safe.

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void dual_offset_lds_safe_kernel(int *out) {
  int tid = threadIdx.x;
  asm volatile(
      "ds_write2_b32 %0, %1, %2 offset0:0 offset1:1\n"
      "s_waitcnt lgkmcnt(0)\n"
      : : "v"(tid * 8), "v"(tid), "v"(tid + 100) : "memory"
  );
  __syncthreads();
  if (tid >= 64) {
    int val;
    asm volatile(
        "ds_read_b32 %0, %1\n"
        "s_waitcnt lgkmcnt(0)\n"
        : "=v"(val) : "v"((tid - 64) * 8)
    );
    out[tid] = val;
  }
}

static constexpr RaceExpectation kDualOffsetLdsRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "LDS",
    .wave = 1,
    .lane = 0,
    .producer = "ds_write2_b32",
    .between = "s_waitcnt",
    .consumer = "ds_read_b32",
};

__attribute__((amdgpu_flat_work_group_size(128, 128)))
__global__ void dual_offset_lds_race_kernel(int *out) {
  int tid = threadIdx.x;
  asm volatile(
      "ds_write2_b32 %0, %1, %2 offset0:0 offset1:1\n"
      "s_waitcnt lgkmcnt(0)\n"
      : : "v"(tid * 8), "v"(tid), "v"(tid + 100) : "memory"
  );
  // BUG: no barrier before cross-wave read.
  if (tid >= 64) {
    int val;
    asm volatile(
        "ds_read_b32 %0, %1\n"
        "s_waitcnt lgkmcnt(0)\n"
        : "=v"(val) : "v"((tid - 64) * 8)
    );
    out[tid] = val;
  }
}

TEST_F(Gfx950RaceTest, dual_offset_lds) {
  // Two dwords per thread span LDS bytes 0-1023. Inline assembly does not
  // allocate static LDS; reserve backing storage explicitly at launch.
  dual_offset_lds_safe_kernel<<<1, 128, 256 * sizeof(int)>>>(alloc<int>(128));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, dual_offset_lds_race) {
  // The racy variant accesses the same 1024 bytes and needs the same backing.
  dual_offset_lds_race_kernel<<<1, 128, 256 * sizeof(int)>>>(alloc<int>(128));
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kDualOffsetLdsRaceExpectation);
}

// --- Scratch store vmcnt accounting ---
// scratch_store consumes a vmcnt slot. A global_load followed by two
// scratch_stores has 3 outstanding vmcnt events. vmcnt(2) drains the
// oldest (the global_load), so reading the loaded register is safe.

__global__ void scratch_vmcnt_safe_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  // Inline scratch instructions do not contribute to the compiler's private
  // frame size. Materialize a small dynamic private access so the kernel
  // descriptor requests real scratch backing, then drain that setup access
  // before establishing the vmcnt sequence this test measures.
  volatile unsigned char scratch_anchor[4];
  scratch_anchor[tid & 3] = static_cast<unsigned char>(tid);
  asm volatile("s_waitcnt vmcnt(0)" ::: "memory");
  float val;
  float tmp1 = 1.0f, tmp2 = 2.0f;
  asm volatile(
      "global_load_dword %0, %3, off\n"       // vmcnt event 0 (oldest)
      "scratch_store_byte %4, %1, off\n"       // vmcnt event 1
      "scratch_store_byte %4, %2, off offset:1\n" // vmcnt event 2 (newest)
      "s_waitcnt vmcnt(2)\n"                   // drain oldest → load complete
      : "=v"(val)
      : "v"(tmp1), "v"(tmp2), "v"(&src[tid]), "v"(0)
  );
  dst[tid] = val;
}

static constexpr RaceExpectation kScratchVmcntRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .producer = "global_load_dword",
};

__global__ void scratch_vmcnt_race_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  // Keep this kernel's scratch provisioning identical to the safe case so the
  // only difference observed by the race detector is the wait threshold below.
  volatile unsigned char scratch_anchor[4];
  scratch_anchor[tid & 3] = static_cast<unsigned char>(tid);
  asm volatile("s_waitcnt vmcnt(0)" ::: "memory");
  float val;
  float tmp1 = 1.0f;
  asm volatile(
      "global_load_dword %0, %2, off\n"    // vmcnt event 0 (oldest)
      "scratch_store_byte %3, %1, off\n"   // vmcnt event 1 (newest)
      "s_waitcnt vmcnt(2)\n"               // BUG: 2 outstanding, need vmcnt(1)
      : "=v"(val)
      : "v"(tmp1), "v"(&src[tid]), "v"(0)
  );
  dst[tid] = val;
}

TEST_F(Gfx950RaceTest, scratch_vmcnt) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  scratch_vmcnt_safe_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, scratch_vmcnt_race) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  scratch_vmcnt_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kScratchVmcntRaceExpectation);
}

// gfx950 enables SRAM ECC, so D16 loads write the full 32-bit VGPR and the
// race detector registers a full-byte-mask pending write. Independent
// low/high-half D16 behavior applies only to targets without SRAM ECC and is
// covered by the architecture-parameterized C++ plugin tests.

// --- VGPR WAW: pending load then instruction write ---

static constexpr RaceExpectation kWawGlobalLoadThenAluExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .access = "write",
    .producer = "global_load_dword",
    .consumer = "v_add_f32",
};

__global__ void waw_global_load_then_alu_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  float tmp = static_cast<float>(tid);
  asm volatile(
      "global_load_dword %0, %1, off\n"
      // BUG: no s_waitcnt before ALU write to the same register.
      // Use a separate source so this isolates WAW rather than RAW.
      "v_add_f32 %0, %2, %2\n"
      : "=&v"(val) : "v"(&src[tid]), "v"(tmp)
  );
  // Keep the racy load and overwrite in one asm block. This separate wait only
  // orders the later store and is not part of the race being exercised.
  asm volatile("s_waitcnt vmcnt(0)\n" ::: "memory");
  dst[tid] = val;
}

__global__ void waw_global_load_then_alu_safe_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float val;
  float tmp = static_cast<float>(tid);
  asm volatile(
      "global_load_dword %0, %1, off\n"
      "s_waitcnt vmcnt(0)\n"
      "v_add_f32 %0, %2, %2\n"
      : "=&v"(val) : "v"(&src[tid]), "v"(tmp)
  );
  dst[tid] = val;
}

static constexpr RaceExpectation kWawGlobalLoadThenMfmaExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .access = "write",
    .producer = "global_load_dwordx4",
    .consumer = "v_mfma",
};

__global__ void waw_global_load_then_mfma_kernel(const int *src, int *out) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  asm volatile(
      "global_load_dwordx4 v[0:3], %0, off\n"
      // BUG: no s_waitcnt before MFMA writes the same VGPR region.
      "v_mfma_f32_4x4x1_16b_f32 v[0:3], v4, v5, 0\n"
      "s_waitcnt vmcnt(0)\n"
      :
      : "v"(&src[tid * 4])
      : "v0", "v1", "v2", "v3", "v4", "v5", "memory"
  );
  out[tid] = tid;
}

TEST_F(Gfx950RaceTest, waw_global_load_then_alu) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  waw_global_load_then_alu_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kWawGlobalLoadThenAluExpectation);
}

TEST_F(Gfx950RaceTest, waw_global_load_then_alu_safe) {
  auto *src = allocWithData<float>(64), *dst = alloc<float>(64);
  waw_global_load_then_alu_safe_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

TEST_F(Gfx950RaceTest, waw_global_load_then_mfma) {
  auto *src = allocWithData<int>(256), *out = alloc<int>(64);
  waw_global_load_then_mfma_kernel<<<1, 64>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kWawGlobalLoadThenMfmaExpectation);
}

// --- f64 VGPR race (64-bit global load + use without waitcnt) ---
// Loads a double via global_load_dwordx2 into a VGPR pair, then
// consumes it with v_fma_f64 without an intervening s_waitcnt.
// Exercises 64-bit VGPR race detection through the scalar read_lane64
// path (v_fma_f64 does not currently have a SIMD fast-path probe).

static constexpr RaceExpectation kF64VgprRaceExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
};

__global__ void f64_vgpr_race_kernel(const double *src, double *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  double val, result;
  asm volatile(
      "global_load_dwordx2 %0, %2, off\n"
      "s_nop 0\n"
      "v_fma_f64 %1, %0, 1.0, 1.0\n"
      : "=&v"(val), "=v"(result) : "v"(&src[tid])
  );
  dst[tid] = result;
}

TEST_F(Gfx950RaceTest, f64_vgpr_race) {
  double *src = allocWithData<double>(64);
  double *dst = alloc<double>(64);
  f64_vgpr_race_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kF64VgprRaceExpectation);
}

__global__ void f64_vgpr_safe_kernel(const double *src, double *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  double val, result;
  asm volatile(
      "global_load_dwordx2 %0, %2, off\n"
      "s_waitcnt vmcnt(0)\n"
      "v_fma_f64 %1, %0, 1.0, 1.0\n"
      : "=&v"(val), "=v"(result) : "v"(&src[tid])
  );
  dst[tid] = result;
}

TEST_F(Gfx950RaceTest, f64_vgpr_safe) {
  double *src = allocWithData<double>(64);
  double *dst = alloc<double>(64);
  f64_vgpr_safe_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
}

static constexpr RaceExpectation kF64VgprWawExpectation{
    .findings = FindingCount::OneOrMore,
    .type = "VGPR",
    .access = "write",
    .producer = "global_load_dwordx2",
    .consumer = "v_fma_f64",
};

__global__ void f64_vgpr_waw_kernel(const double *src, double *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  double val;
  double tmp = static_cast<double>(tid) + 1.0;
  asm volatile(
      "global_load_dwordx2 %0, %1, off\n"
      // BUG: no s_waitcnt before a 64-bit ALU write to the same VGPR pair.
      "v_fma_f64 %0, %2, 1.0, 1.0\n"
      "s_waitcnt vmcnt(0)\n"
      : "=&v"(val) : "v"(&src[tid]), "v"(tmp)
  );
  dst[tid] = val;
}

TEST_F(Gfx950RaceTest, f64_vgpr_waw) {
  double *src = allocWithData<double>(64);
  double *dst = alloc<double>(64);
  f64_vgpr_waw_kernel<<<1, 64>>>(src, dst);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace(kF64VgprWawExpectation);
}

int main(int argc, char **argv) {
  ::testing::InitGoogleTest(&argc, argv);
  return RUN_ALL_TESTS();
}
