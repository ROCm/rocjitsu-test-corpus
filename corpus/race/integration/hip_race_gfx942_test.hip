// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include <gtest/gtest.h>
#include <hip/hip_runtime.h>

#include <cstdio>

#include "race_test_support.hpp"

#include <vector>

namespace {

using rocjitsu::test::global_to_lds_same_wave_kernel;
using rocjitsu::test::LdsLoad;
using rocjitsu::test::RaceExpectation;

// Cases ending in _race must report a race; all other cases must remain clean.
using VmemRaceTest = rocjitsu::test::RaceTestBase;

constexpr int kLanes = 64; // gfx942 runs wave64.

// As the simulator executes it on gfx942, a load with an LDS destination
// writes one dword per active lane, at M0 + 4 * lane of the workgroup's LDS,
// and completes on vmcnt: the wave must wait on vmcnt before it reads the
// destination.
TEST_F(VmemRaceTest, global_to_lds_dword) {
  auto *src = allocWithData<unsigned>(kLanes), *out = alloc<unsigned>(kLanes);
  global_to_lds_same_wave_kernel<LdsLoad::Dword, true>
      <<<1, kLanes, kLanes * sizeof(unsigned)>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectNoRace();
  std::vector<unsigned> expected(kLanes);
  for (int lane = 0; lane < kLanes; ++lane)
    expected[lane] = static_cast<unsigned>(lane);
  ExpectValues(out, expected);
}

TEST_F(VmemRaceTest, global_to_lds_dword_race) {
  auto *src = allocWithData<unsigned>(kLanes), *out = alloc<unsigned>(kLanes);
  global_to_lds_same_wave_kernel<LdsLoad::Dword, false>
      <<<1, kLanes, kLanes * sizeof(unsigned)>>>(src, out);
  RACE_HIP_CHECK(hipGetLastError());
  sync();
  ExpectRace({.kernel = "global_to_lds_same_wave_kernel",
              .type = "LDS",
              .access = "read",
              .producer = "global_load_lds_dword",
              .consumer = "ds_read_b32"});
}

} // namespace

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
