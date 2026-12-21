// Copyright Advanced Micro Devices, Inc., or its affiliates.
// SPDX-License-Identifier: MIT

#include <gtest/gtest.h>
#include <hip/hip_runtime.h>

#include "race_test_support.hpp"

#include <algorithm>
#include <initializer_list>
#include <string>
#include <vector>

int main(int argc, char **argv) {
  ::testing::InitGoogleTest(&argc, argv);
  const int result = RUN_ALL_TESTS();
  return hipDeviceReset() == hipSuccess ? result : 1;
}

namespace {

using rocjitsu::test::RaceExpectation;
using rocjitsu::test::RaceRecord;

constexpr unsigned kWaveSize = 64;
constexpr unsigned kDst = 0;
constexpr unsigned kSrc = 4;
constexpr unsigned kLdsBytes = kSrc + sizeof(unsigned);

__device__ void store(unsigned address, unsigned value) {
  asm volatile("ds_write_b32 %0, %1" : : "v"(address), "v"(value) : "memory");
}

__device__ void wait_and_barrier() {
  asm volatile("s_waitcnt lgkmcnt(0)\n"
               "s_barrier" ::
                   : "memory");
}

// One workgroup of three wave64s. Lane 0 of each wave accesses LDS. Both
// waits and barriers run in every wave, including the wave that only reads.
//
// Wave 0                          Wave 1                         Wave 2
// ds_write_b32 [src], first       ds_write_b32 [src], second
// s_waitcnt lgkmcnt(0)            s_waitcnt lgkmcnt(0)
// s_barrier                       s_barrier                      s_barrier
//
// ds_write_src2_b32 vDst offset:1  ds_write_b32 [dst], 7
// s_waitcnt lgkmcnt(0)            s_waitcnt lgkmcnt(0)
// s_barrier                       s_barrier                      s_barrier
//
//                                                                ds_read_b32 vOut, [dst]
//                                                                s_waitcnt lgkmcnt(0)
//
// The first barrier orders both writes to src before the SRC2 read at src.
// The second orders both writes to dst before wave 2's read. The two writes
// in each phase remain unordered with each other. On gfx908 the immediate
// SRC2 offset is in dwords, so offset:1 reads dst + 4 and writes dst.
// Reversing the roles exchanges which physical wave issues each write.
__global__ void lds_waw_src2_schedule(unsigned first, unsigned second, bool reverse_writers,
                                      unsigned *out) {
  const unsigned wave = threadIdx.x / kWaveSize;
  const unsigned lane = threadIdx.x % kWaveSize;
  const unsigned src2_wave = reverse_writers ? 1 : 0;

  asm volatile("s_mov_b32 m0, -1" ::: "m0");
  if (lane == 0 && wave < 2)
    store(kSrc, wave == src2_wave ? first : second);
  wait_and_barrier();

  if (lane == 0 && wave < 2) {
    if (wave == src2_wave)
      asm volatile("ds_write_src2_b32 %0 offset:1" : : "v"(kDst) : "memory");
    else
      store(kDst, 7);
  }
  wait_and_barrier();

  if (lane == 0 && wave == 2) {
    unsigned result;
    asm volatile("ds_read_b32 %0, %1\n"
                 "s_waitcnt lgkmcnt(0)"
                 : "=v"(result)
                 : "v"(kDst)
                 : "memory");
    out[reverse_writers] = result;
  }
}

// Wave 0 initializes both dwords, then both waves wait and reach a barrier.
// Lane 0 of each wave then issues one of these accesses, with no ordering
// between them:
//
// Add wave                        Store wave
// ds_add_src2_u32 vDst offset:1    ds_write_b32 vDst, vSeven
// ; reads dst and src, writes dst ; writes dst
//
// The write to src is already ordered, so the only conflict is at dst.
// Unlike DS_WRITE_SRC2, the add needs the old value at dst.
__global__ void lds_src2_add_destination(bool reverse_writers) {
  const unsigned wave = threadIdx.x / kWaveSize;
  const unsigned lane = threadIdx.x % kWaveSize;
  const unsigned add_wave = reverse_writers ? 1 : 0;

  asm volatile("s_mov_b32 m0, -1" ::: "m0");
  if (threadIdx.x == 0) {
    store(kDst, 3);
    store(kSrc, 5);
  }
  wait_and_barrier();

  // Stagger issue without ordering the accesses. Swapping the wave roles
  // lets the simulator exercise each instruction issuing first.
  if (wave == 0)
    asm volatile(".rept 16\n"
                 "s_nop 0\n"
                 ".endr" ::
                     : "memory");

  if (lane == 0) {
    if (wave == add_wave)
      asm volatile("ds_add_src2_u32 %0 offset:1" : : "v"(kDst) : "memory");
    else
      store(kDst, 7);
  }
  asm volatile("s_waitcnt lgkmcnt(0)" ::: "memory");
}

class Gfx908Src2RaceTest : public rocjitsu::test::RaceTestBase {
protected:
  unsigned *run(unsigned first, unsigned second) {
    auto *out = allocFilled<unsigned>(2, ~0u);
    for (bool reverse_writers : {false, true}) {
      lds_waw_src2_schedule<<<1, 3 * kWaveSize, kLdsBytes>>>(first, second, reverse_writers, out);
      RACE_HIP_CHECK(hipGetLastError());
      sync();
    }
    return out;
  }

  static bool is_waw(const RaceRecord &record, unsigned address, int wave, const char *consumer) {
    const RaceExpectation expected{
        .type = "LDS", .access = "read", .wave = wave, .lane = 0, .consumer = consumer};
    return record.reg == static_cast<int>(address) &&
           record.message.find("write-after-write (WAW)") != std::string::npos &&
           rocjitsu::test::matchRaceRecord(record, expected).ok();
  }
};

// Both source writes store 7. The SRC2 instruction writes 7 to dst and
// the plain DS store also writes 7 there. Both reads have a single value.
TEST_F(Gfx908Src2RaceTest, lds_waw_src2_same_value) {
  auto *out = run(7, 7);
  ExpectNoRace();
  ExpectValues(out, std::vector<unsigned>{7, 7});
}

// The source can hold 7 or 8. The SRC2 read at src must report in either
// wave arrangement, regardless of which value it reads in this run.
TEST_F(Gfx908Src2RaceTest, lds_waw_src2_source_differs) {
  run(7, 8);
  const auto parsed = rocjitsu::test::parseRaceLogFromEnvironment();
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  for (int wave : {0, 1}) {
    EXPECT_TRUE(std::ranges::any_of(parsed.records,
                                    [wave](const RaceRecord &record) {
                                      return is_waw(record, kSrc, wave, "ds_write_src2_b32");
                                    }))
        << "Expected a WAW on src at the SRC2 instruction in wave " << wave;
  }
}

// The source can only hold 8. The two writers to dst store 8 and 7.
// Each dispatch reports at wave 2's read, with both destination values.
TEST_F(Gfx908Src2RaceTest, lds_waw_src2_destination_differs) {
  run(8, 8);
  const auto parsed = rocjitsu::test::parseRaceLogFromEnvironment();
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  ASSERT_EQ(parsed.records.size(), 2u);
  EXPECT_NE(parsed.records[0].dispatch, parsed.records[1].dispatch);
  for (const RaceRecord &record : parsed.records) {
    EXPECT_TRUE(is_waw(record, kDst, 2, "ds_read_b32")) << record.message;
    EXPECT_NE(record.message.find("write from an LDS source at PC"), std::string::npos)
        << record.message;
    EXPECT_NE(record.message.find("storing 07 00 00 00"), std::string::npos) << record.message;
    EXPECT_NE(record.message.find("storing 08 00 00 00"), std::string::npos) << record.message;
  }
}

// With lds_waw off, the store conflicts with the add's read at dst.
TEST_F(Gfx908Src2RaceTest, lds_src2_add_destination_race) {
  for (bool reverse_writers : {false, true}) {
    lds_src2_add_destination<<<1, 2 * kWaveSize, kLdsBytes>>>(reverse_writers);
    RACE_HIP_CHECK(hipGetLastError());
    sync();
  }

  const auto parsed = rocjitsu::test::parseRaceLogFromEnvironment();
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  ASSERT_EQ(parsed.records.size(), 2u);
  EXPECT_NE(parsed.records[0].dispatch, parsed.records[1].dispatch);
  for (const RaceRecord &record : parsed.records) {
    // A store first gives RAW at the add; an add first gives WAR at the store.
    const bool raw = record.access == "read";
    const RaceExpectation expected{.type = "LDS",
                                   .access = raw ? "read" : "write",
                                   .lane = 0,
                                   .producer = raw ? "ds_write_b32" : "ds_add_src2_u32",
                                   .consumer = raw ? "ds_add_src2_u32" : "ds_write_b32"};
    const auto matched = rocjitsu::test::matchRaceRecord(record, expected);
    EXPECT_TRUE(matched.ok()) << matched.message() << '\n' << record.message;
    EXPECT_EQ(record.reg, static_cast<int>(kDst)) << record.message;
    EXPECT_NE(record.message.find(raw ? "read-after-write (RAW)" : "write-after-read (WAR)"),
              std::string::npos)
        << record.message;
  }
}

} // namespace
