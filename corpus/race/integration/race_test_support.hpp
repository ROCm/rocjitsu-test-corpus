// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#pragma once

#include <gtest/gtest.h>
#include <hip/hip_runtime.h>

#include "race_log_expectation.hpp"

#include <cstdint>
#include <cstdio>
#include <initializer_list>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>

namespace rocjitsu::test {

// Throwing stops the current GoogleTest body, including callers of pointer-
// returning fixture helpers. A nonfatal expectation would continue with an
// invalid allocation or incomplete copy. Deliberately racy kernels still
// require successful HIP operations; only their detector findings may differ.
inline void checkHip(hipError_t status, const char *operation, const char *file, int line) {
  if (status != hipSuccess)
    throw std::runtime_error(std::string(operation) + " failed: " + hipGetErrorString(status) +
                             " (" + std::to_string(status) + ") at " + file + ":" +
                             std::to_string(line));
}

#define RACE_HIP_CHECK(operation)                                                                  \
  ::rocjitsu::test::checkHip((operation), #operation, __FILE__, __LINE__)

/// Common issue-capacity probes. Target suites instantiate these with their
/// architectural counter capacities and keep target-specific expectations.
/// Each probe passes its LDS word's address into the asm, so the compiler keeps
/// the `lds` array and the store that fills it.
template <int YoungerLoads> __global__ void vmcnt_capacity_kernel(const float *src, float *dst) {
  int tid = threadIdx.x + blockIdx.x * blockDim.x;
  float producer, younger, result;
  asm volatile("global_load_dword %[producer], %[address], off\n"
               ".rept %c[younger_loads]\n"
               "global_load_dword %[younger], %[address], off\n"
               ".endr\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [younger] "=&v"(younger), [result] "=&v"(result)
               : [address] "v"(&src[tid]), [younger_loads] "n"(YoungerLoads)
               : "memory");
  dst[tid] = result;
}

template <int YoungerReads> __global__ void lgkmcnt_capacity_kernel(int *dst) {
  __shared__ int lds[64];
  int tid = threadIdx.x;
  lds[tid] = tid + 1;
  __syncthreads();
  const unsigned address = static_cast<unsigned>(reinterpret_cast<uintptr_t>(&lds[tid]));

  int producer, younger, result;
  asm volatile("ds_read_b32 %[producer], %[address]\n"
               ".rept %c[younger_reads]\n"
               "ds_read_b32 %[younger], %[address]\n"
               ".endr\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [younger] "=&v"(younger), [result] "=&v"(result)
               : [address] "v"(address), [younger_reads] "n"(YoungerReads)
               : "memory");
  dst[tid] = result;
}

/// Fill LGKMCNT with ordered LDS reads, then issue an unordered scalar load.
/// At capacity, the scalar issue proves that the oldest LDS read completed;
/// one token below capacity, consuming that LDS result must still race.
template <int YoungerReads>
__global__ void mixed_lgkmcnt_capacity_kernel(const int *scalar_src, int *dst) {
  __shared__ int lds[64];
  int tid = threadIdx.x;
  lds[tid] = tid + 1;
  __syncthreads();
  const unsigned address = static_cast<unsigned>(reinterpret_cast<uintptr_t>(&lds[tid]));

  int producer, younger, scalar_result, result;
  asm volatile("ds_read_b32 %[producer], %[lds_address]\n"
               ".rept %c[younger_reads]\n"
               "ds_read_b32 %[younger], %[lds_address]\n"
               ".endr\n"
               "s_load_dword %[scalar_result], %[scalar_address], 0x0\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [younger] "=&v"(younger),
                 [scalar_result] "=s"(scalar_result), [result] "=&v"(result)
               : [lds_address] "v"(address), [scalar_address] "s"(scalar_src),
                 [younger_reads] "n"(YoungerReads)
               : "memory");
  dst[tid] = result;
}

/// Exercise the decoded two-token count for a wide scalar load. With one
/// fewer LDS token than the one-DWORD case, the wide issue still forces the
/// oldest ordered LDS read to complete.
template <int YoungerReads>
__global__ void wide_scalar_lgkmcnt_capacity_kernel(const uint64_t *scalar_src, int *dst) {
  __shared__ int lds[64];
  int tid = threadIdx.x;
  lds[tid] = tid + 1;
  __syncthreads();
  const unsigned address = static_cast<unsigned>(reinterpret_cast<uintptr_t>(&lds[tid]));

  int producer, younger, result;
  uint64_t scalar_result;
  asm volatile("ds_read_b32 %[producer], %[lds_address]\n"
               ".rept %c[younger_reads]\n"
               "ds_read_b32 %[younger], %[lds_address]\n"
               ".endr\n"
               "s_load_dwordx2 %[scalar_result], %[scalar_address], 0x0\n"
               "v_mov_b32 %[result], %[producer]\n"
               : [producer] "=&v"(producer), [younger] "=&v"(younger),
                 [scalar_result] "=s"(scalar_result), [result] "=&v"(result)
               : [lds_address] "v"(address), [scalar_address] "s"(scalar_src),
                 [younger_reads] "n"(YoungerReads)
               : "memory");
  dst[tid] = result;
}

/// Which direct-to-LDS load global_to_lds_same_wave_kernel issues.
enum class LdsLoad { Dword, Ubyte };

/// One wave64 wave: each lane loads the element at `src[lane]` straight into
/// its own LDS dword and reads that dword back. `Wait` selects whether the
/// wave waits on vmcnt, the counter the load completes on, before the read.
/// Load, wait and read share one assembly block so the compiler cannot add a
/// wait to the missing-wait case. The launch must reserve 64 dwords of LDS.
template <LdsLoad Load, bool Wait>
__global__ void global_to_lds_same_wave_kernel(const unsigned *src, unsigned *out) {
  const unsigned tid = threadIdx.x;
  unsigned value, saved_m0;
  asm volatile("s_mov_b32 %[saved_m0], m0\n"
               "s_mov_b32 m0, 0\n"
               ".if %c[ubyte]\n"
               "global_load_lds_ubyte %[source], off\n"
               ".else\n"
               "global_load_lds_dword %[source], off\n"
               ".endif\n"
               ".if %c[wait]\n"
               "s_waitcnt vmcnt(0)\n"
               ".endif\n"
               "ds_read_b32 %[value], %[lds_address]\n"
               "s_waitcnt vmcnt(0) lgkmcnt(0)\n"
               "s_mov_b32 m0, %[saved_m0]\n"
               : [value] "=&v"(value), [saved_m0] "=&s"(saved_m0)
               : [source] "v"(src + tid), [lds_address] "v"(tid * 4),
                 [ubyte] "n"(Load == LdsLoad::Ubyte), [wait] "n"(Wait)
               : "memory");
  out[tid] = value;
}

class RaceTestBase : public ::testing::Test {
protected:
  template <typename T> T *alloc(int count) {
    T *pointer = nullptr;
    RACE_HIP_CHECK(hipMalloc(&pointer, count * sizeof(T)));
    return pointer;
  }

  template <typename T> T *allocWithData(int count) {
    T *pointer = alloc<T>(count);
    std::vector<T> host(count);
    for (int index = 0; index < count; ++index)
      host[index] = static_cast<T>(index);
    RACE_HIP_CHECK(hipMemcpy(pointer, host.data(), count * sizeof(T), hipMemcpyHostToDevice));
    return pointer;
  }

  /// Allocate `count` elements, each set to `value`.
  template <typename T> T *allocFilled(int count, T value) {
    T *pointer = alloc<T>(count);
    std::vector<T> host(count, value);
    RACE_HIP_CHECK(hipMemcpy(pointer, host.data(), count * sizeof(T), hipMemcpyHostToDevice));
    return pointer;
  }

  /// Copy `expected.size()` elements back from `device` and compare them.
  template <typename T> void ExpectValues(const T *device, const std::vector<T> &expected) {
    std::vector<T> host(expected.size());
    RACE_HIP_CHECK(
        hipMemcpy(host.data(), device, host.size() * sizeof(T), hipMemcpyDeviceToHost));
    EXPECT_EQ(host, expected);
  }

  void sync() { RACE_HIP_CHECK(hipDeviceSynchronize()); }

  void ExpectNoRace() {
    const RaceLogParseResult parsed = parseRaceLogFromEnvironment();
    ASSERT_TRUE(parsed.ok()) << parsed.error;
    if (!parsed.records.empty()) {
      for (const auto &record : parsed.records) {
        std::fprintf(stderr, "  [%s symbol=%s dispatch=%d %s reg=%d wg=%s] %s\n",
                     record.kernel.c_str(), record.symbol.c_str(), record.dispatch,
                     record.type.c_str(), record.reg, record.workgroup.c_str(),
                     record.message.c_str());
      }
    }
    EXPECT_TRUE(parsed.records.empty()) << "Expected no races, got " << parsed.records.size();
  }

  void ExpectRace(const RaceExpectation &expected) {
    const RaceLogParseResult parsed = parseRaceLogFromEnvironment();
    ASSERT_TRUE(parsed.ok()) << parsed.error;
    const RaceExpectationMatchResult matched = matchRaceExpectation(parsed.records, expected);
    EXPECT_TRUE(matched.ok()) << matched.message();
  }

  /// A read-modify-write does not retire an unwaited memory result. Check
  /// both accesses and a later consumer, retaining the same producer/context.
  void ExpectReadModifyWriteAndLaterUse(const RaceExpectation &rmw, const char *later_consumer) {
    const RaceLogParseResult parsed = parseRaceLogFromEnvironment();
    ASSERT_TRUE(parsed.ok()) << parsed.error;
    EXPECT_EQ(parsed.records.size(), 3u);

    const auto expect_access = [&](const char *access, const char *consumer) {
      RaceExpectation expected = rmw;
      expected.findings = FindingCount::OneOrMore;
      expected.access = access;
      expected.consumer = consumer;
      const RaceExpectationMatchResult matched = matchRaceExpectation(parsed.records, expected);
      EXPECT_TRUE(matched.ok()) << matched.message();
    };
    expect_access("read", rmw.consumer);
    expect_access("write", rmw.consumer);
    expect_access("read", later_consumer);
  }

  /// Expect a race matching any of `alternatives`, for a race whose reported
  /// direction depends on the order the waves run in.
  void ExpectAnyRace(std::initializer_list<RaceExpectation> alternatives) {
    const RaceLogParseResult parsed = parseRaceLogFromEnvironment();
    ASSERT_TRUE(parsed.ok()) << parsed.error;
    const std::span<const RaceExpectation> choices(alternatives.begin(), alternatives.size());
    const RaceExpectationMatchResult matched = matchAnyRaceExpectation(parsed.records, choices);
    EXPECT_TRUE(matched.ok()) << matched.message();
  }
};

} // namespace rocjitsu::test
