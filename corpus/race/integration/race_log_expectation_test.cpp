// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include "race_log_expectation.hpp"

#include <gtest/gtest.h>

#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace rocjitsu::test {
namespace {

constexpr std::string_view kValidRaceLog =
    "[rocjitsu] Kernel dispatch: \"racy_kernel\" symbol=\"racy_kernel\"\n"
    "RACE kernel=racy_kernel symbol=_Z11racy_kernelPKfPf dispatch=3 "
    "type=VGPR access=read reg=2 wave=0 lane=1 wg=2,3,4 conflict=unknown\n"
    "Race on VGPR v2 [workgroup (2, 3, 4), wave 0, lane 1]\n"
    "  ==>  0x100  global_load_dword v2, v[0:1], off\n"
    "       0x104  s_waitcnt vmcnt(1)\n"
    "  ==>  0x108  global_store_dword v[0:1], v2, off\n"
    "END_RACE\n"
    "\n"
    "========================================\n"
    " ROCJITSU RACE DETECTION SUMMARY\n"
    "========================================\n"
    "  1 race(s) detected\n"
    "========================================\n";

RaceLogParseResult parse(std::string_view log) {
  std::istringstream input{std::string(log)};
  return parseRaceLog(input);
}

std::vector<RaceRecord> validRaceRecords() {
  RaceLogParseResult parsed = parse(kValidRaceLog);
  EXPECT_TRUE(parsed.ok()) << parsed.error;
  return std::move(parsed.records);
}

void expectMatchError(const RaceExpectationMatchResult &matched, std::string_view error) {
  EXPECT_FALSE(matched.ok());
  EXPECT_NE(matched.message().find(error), std::string::npos) << matched.message();
}

class EnvironmentGuard {
public:
  explicit EnvironmentGuard(const char *name) : name_(name) {
    if (const char *value = std::getenv(name); value != nullptr) {
      was_set_ = true;
      value_ = value;
    }
  }

  ~EnvironmentGuard() {
    if (was_set_)
      set(value_);
    else
      unset();
  }

  void set(const std::string &value) {
#ifdef _WIN32
    (void)_putenv_s(name_.c_str(), value.c_str());
#else
    (void)setenv(name_.c_str(), value.c_str(), 1);
#endif
  }

  void unset() {
#ifdef _WIN32
    (void)_putenv_s(name_.c_str(), "");
#else
    (void)unsetenv(name_.c_str());
#endif
  }

private:
  std::string name_;
  std::string value_;
  bool was_set_ = false;
};

class TemporaryCaseDirectory {
public:
  TemporaryCaseDirectory()
      : original_(std::filesystem::current_path()),
        directory_(std::filesystem::temp_directory_path() /
                   ("rocjitsu-race-log-test-" +
                    std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()))) {
    std::filesystem::create_directory(directory_);
    std::filesystem::current_path(directory_);
  }

  ~TemporaryCaseDirectory() {
    std::error_code ignored;
    std::filesystem::current_path(original_, ignored);
    std::filesystem::remove_all(directory_, ignored);
  }

private:
  std::filesystem::path original_;
  std::filesystem::path directory_;
};

TEST(RaceLogExpectationTest, ParsesValidEmptyLog) {
  const RaceLogParseResult parsed =
      parse("[rocjitsu] Kernel dispatch: \"clean_kernel\" symbol=\"clean_kernel\"\n"
            " ROCJITSU RACE DETECTION SUMMARY\n"
            " No races detected.\n");

  ASSERT_TRUE(parsed.ok()) << parsed.error;
  EXPECT_TRUE(parsed.records.empty());
}

TEST(RaceLogExpectationTest, ParsesDispatchOnlyEmptyLog) {
  const RaceLogParseResult parsed =
      parse("[rocjitsu] Kernel dispatch: \"clean_kernel\" symbol=\"clean_kernel\"\n");

  ASSERT_TRUE(parsed.ok()) << parsed.error;
  EXPECT_TRUE(parsed.records.empty());
}

TEST(RaceLogExpectationTest, RejectsEmptyLog) {
  const RaceLogParseResult parsed = parse("");

  EXPECT_FALSE(parsed.ok());
  EXPECT_NE(parsed.error.find("no recognizable race-plugin output"), std::string::npos);
}

TEST(RaceLogExpectationTest, RejectsUnrecognizedLog) {
  const RaceLogParseResult parsed = parse("unrelated output\nwithout any race plugin evidence\n");

  EXPECT_FALSE(parsed.ok());
  EXPECT_NE(parsed.error.find("no recognizable race-plugin output"), std::string::npos);
}

TEST(RaceLogExpectationTest, ParsesValidRaceAndTrace) {
  const RaceLogParseResult parsed = parse(kValidRaceLog);

  ASSERT_TRUE(parsed.ok()) << parsed.error;
  ASSERT_EQ(parsed.records.size(), 1u);
  const RaceRecord &record = parsed.records.front();
  EXPECT_EQ(record.kernel, "racy_kernel");
  EXPECT_EQ(record.symbol, "_Z11racy_kernelPKfPf");
  EXPECT_EQ(record.dispatch, 3);
  EXPECT_EQ(record.type, "VGPR");
  EXPECT_EQ(record.access, "read");
  EXPECT_EQ(record.reg, 2);
  EXPECT_EQ(record.wave, 0);
  EXPECT_EQ(record.lane, 1);
  EXPECT_EQ(record.workgroup, "2,3,4");
  EXPECT_EQ(record.conflict, "unknown");

  const TraceSections trace = parseTrace(record);
  EXPECT_EQ(trace.marker_count, 2u);
  EXPECT_NE(trace.header.find("VGPR"), std::string::npos);
  EXPECT_NE(trace.producer.find("global_load_dword"), std::string::npos);
  ASSERT_EQ(trace.between.size(), 1u);
  EXPECT_NE(trace.between.front().find("s_waitcnt"), std::string::npos);
  EXPECT_NE(trace.consumer.find("global_store_dword"), std::string::npos);
}

TEST(RaceLogExpectationTest, RejectsUnterminatedRaceBlock) {
  const std::string truncated =
      std::string(kValidRaceLog.substr(0, kValidRaceLog.find("END_RACE")));
  const RaceLogParseResult parsed = parse(truncated);

  EXPECT_FALSE(parsed.ok());
  EXPECT_NE(parsed.error.find("before END_RACE"), std::string::npos);
}

TEST(RaceLogExpectationTest, RejectsMalformedInteger) {
  std::string malformed(kValidRaceLog);
  malformed.replace(malformed.find("dispatch=3"), std::string("dispatch=3").size(),
                    "dispatch=three");
  const RaceLogParseResult parsed = parse(malformed);

  EXPECT_FALSE(parsed.ok());
  EXPECT_NE(parsed.error.find("invalid dispatch"), std::string::npos);
}

TEST(RaceLogExpectationTest, RejectsMissingRequiredField) {
  std::string malformed(kValidRaceLog);
  malformed.erase(malformed.find(" access=read"), std::string(" access=read").size());
  const RaceLogParseResult parsed = parse(malformed);

  EXPECT_FALSE(parsed.ok());
  EXPECT_NE(parsed.error.find("missing one or more required fields"), std::string::npos);
}

TEST(RaceLogExpectationTest, RejectsDuplicateField) {
  std::string malformed(kValidRaceLog);
  malformed.insert(malformed.find(" type=VGPR"), " dispatch=4");
  const RaceLogParseResult parsed = parse(malformed);

  EXPECT_FALSE(parsed.ok());
  EXPECT_NE(parsed.error.find("duplicate header field 'dispatch'"), std::string::npos);
}

TEST(RaceLogExpectationTest, IgnoresUnknownHeaderField) {
  std::string extended(kValidRaceLog);
  extended.insert(extended.find(" conflict=unknown"), " future=value");
  const RaceLogParseResult parsed = parse(extended);

  ASSERT_TRUE(parsed.ok()) << parsed.error;
  ASSERT_EQ(parsed.records.size(), 1u);
  EXPECT_EQ(parsed.records.front().conflict, "unknown");
}

TEST(RaceLogExpectationTest, MissingEnvironmentFails) {
  EnvironmentGuard environment("RJ_SINK_DIR");
  environment.unset();

  const RaceLogParseResult parsed = parseRaceLogFromEnvironment();

  EXPECT_FALSE(parsed.ok());
  EXPECT_EQ(parsed.error, "RJ_SINK_DIR is not set");
}

TEST(RaceLogExpectationTest, RejectsEnvironmentOutsideCurrentCase) {
  EnvironmentGuard environment("RJ_SINK_DIR");
  for (const auto &directory : {std::filesystem::current_path().parent_path() / "plugins",
                               std::filesystem::path("../plugins")}) {
    environment.set(directory.string());
    const RaceLogParseResult parsed = parseRaceLogFromEnvironment();
    EXPECT_FALSE(parsed.ok());
    EXPECT_EQ(parsed.error, "RJ_SINK_DIR must name the current case's plugins directory");
  }
}

TEST(RaceLogExpectationTest, ReadsCurrentCaseLog) {
  TemporaryCaseDirectory case_directory;
  const auto directory = std::filesystem::current_path() / "plugins";
  ASSERT_FALSE(std::filesystem::exists(directory));
  ASSERT_TRUE(std::filesystem::create_directory(directory));
  {
    std::ofstream log(directory / "race.log");
    ASSERT_TRUE(log.is_open());
    log << kValidRaceLog;
  }
  EnvironmentGuard environment("RJ_SINK_DIR");
  environment.set(directory.string());
  const RaceLogParseResult parsed = parseRaceLogFromEnvironment();
  EXPECT_TRUE(parsed.ok()) << parsed.error;
  EXPECT_EQ(parsed.records.size(), 1u);
}

TEST(RaceLogExpectationTest, MissingFileFails) {
  TemporaryCaseDirectory case_directory;
  const std::filesystem::path missing =
      std::filesystem::current_path() / "missing" / "race.log";
  const RaceLogParseResult parsed = parseRaceLogFile(missing);

  EXPECT_FALSE(parsed.ok());
  EXPECT_NE(parsed.error.find("could not open race log"), std::string::npos);
}

TEST(RaceLogExpectationTest, MatchesStructuredExpectation) {
  const RaceLogParseResult parsed = parse(kValidRaceLog);
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  const RaceExpectation expected{
      .kernel = "racy_kernel",
      .type = "VGPR",
      .access = "read",
      .wave = 0,
      .lane = 1,
      .producer = "global_load_dword",
      .between = "s_waitcnt",
      .consumer = "global_store_dword",
  };

  const RaceExpectationMatchResult matched = matchRaceExpectation(parsed.records, expected);

  EXPECT_TRUE(matched.ok()) << matched.message();
}

TEST(RaceLogExpectationTest, RejectsFindingCountMismatches) {
  const RaceExpectation exactly_one;
  expectMatchError(matchRaceExpectation({}, exactly_one), "expected exactly one race, got 0");

  std::vector<RaceRecord> two_records = validRaceRecords();
  ASSERT_EQ(two_records.size(), 1u);
  two_records.push_back(two_records.front());
  expectMatchError(matchRaceExpectation(two_records, exactly_one),
                   "expected exactly one race, got 2");

  const RaceExpectation one_or_more{
      .findings = FindingCount::OneOrMore,
  };
  expectMatchError(matchRaceExpectation({}, one_or_more), "expected at least one race, got none");
}

TEST(RaceLogExpectationTest, OneOrMoreFindsMatchingRecordAfterMismatch) {
  std::vector<RaceRecord> records = validRaceRecords();
  ASSERT_EQ(records.size(), 1u);
  RaceRecord mismatch = records.front();
  mismatch.type = "SGPR";
  records.insert(records.begin(), std::move(mismatch));

  const RaceExpectation one_or_more{
      .findings = FindingCount::OneOrMore,
      .type = "VGPR",
  };
  const RaceExpectation exactly_one{
      .type = "VGPR",
  };

  const RaceExpectationMatchResult matched = matchRaceExpectation(records, one_or_more);

  EXPECT_TRUE(matched.ok()) << matched.message();
  expectMatchError(matchRaceExpectation(records, exactly_one), "expected exactly one race, got 2");
}

TEST(RaceLogExpectationTest, MatchesAnyAlternative) {
  const std::vector<RaceRecord> records = validRaceRecords();
  const RaceExpectation alternatives[] = {{.type = "SGPR"}, {.type = "VGPR"}};

  const RaceExpectationMatchResult matched = matchAnyRaceExpectation(records, alternatives);

  EXPECT_TRUE(matched.ok()) << matched.message();
}

TEST(RaceLogExpectationTest, ReportsEveryAlternativeWhenNoneMatches) {
  const std::vector<RaceRecord> records = validRaceRecords();
  const RaceExpectation alternatives[] = {{.type = "SGPR"}, {.type = "LDS"}};

  const RaceExpectationMatchResult matched = matchAnyRaceExpectation(records, alternatives);

  expectMatchError(matched, "alternative 1 did not match:");
  expectMatchError(matched, "alternative 2 did not match:");
  expectMatchError(matched, "SGPR");
  expectMatchError(matched, "LDS");
}

TEST(RaceLogExpectationTest, RejectsEmptyAlternatives) {
  expectMatchError(matchAnyRaceExpectation(validRaceRecords(), {}),
                   "no race expectations to match");
}

TEST(RaceLogExpectationTest, RejectsInvalidDispatchIdentity) {
  std::vector<RaceRecord> records = validRaceRecords();
  ASSERT_EQ(records.size(), 1u);
  records.front().kernel = "?";
  records.front().symbol.clear();
  records.front().dispatch = 0;

  const RaceExpectation expected{
      .kernel = "racy_kernel",
  };
  const RaceExpectationMatchResult matched = matchRaceExpectation(records, expected);

  expectMatchError(matched, "kernel name is unresolved");
  expectMatchError(matched, "missing kernel symbol");
  expectMatchError(matched, "dispatch id must be positive");
}

TEST(RaceLogExpectationTest, ReportsAllNormalizedFieldMismatches) {
  const std::vector<RaceRecord> records = validRaceRecords();
  ASSERT_EQ(records.size(), 1u);
  const RaceExpectation expected{
      .type = "SGPR",
      .access = "write",
      .wave = 2,
      .lane = 3,
  };

  const RaceExpectationMatchResult matched = matchRaceExpectation(records, expected);

  expectMatchError(matched, "race type mismatch");
  expectMatchError(matched, "race access mismatch");
  expectMatchError(matched, "wave mismatch");
  expectMatchError(matched, "lane mismatch");
}

TEST(RaceLogExpectationTest, ReportsAllTraceSectionMismatches) {
  const std::vector<RaceRecord> records = validRaceRecords();
  ASSERT_EQ(records.size(), 1u);
  const RaceExpectation expected{
      .producer = "buffer_load_dword",
      .between = "s_barrier",
      .consumer = "v_add_f32",
  };

  const RaceExpectationMatchResult matched = matchRaceExpectation(records, expected);

  expectMatchError(matched, "producer trace");
  expectMatchError(matched, "intervening trace");
  expectMatchError(matched, "consumer trace");
}

TEST(RaceLogExpectationTest, MissingExpectedTraceMarkerFails) {
  const RaceLogParseResult parsed = parse(kValidRaceLog);
  ASSERT_TRUE(parsed.ok()) << parsed.error;
  const RaceExpectation expected{
      .type = "VGPR",
      .consumer = "v_add_f32",
  };

  const RaceExpectationMatchResult matched = matchRaceExpectation(parsed.records, expected);

  EXPECT_FALSE(matched.ok());
  EXPECT_NE(matched.message().find("consumer trace"), std::string::npos);
}

// --- The barrier a conflicting access crossed in flight ---

constexpr std::string_view kBarrierRaceLog =
    "[rocjitsu] Kernel dispatch: \"racy_kernel\" symbol=\"racy_kernel\"\n"
    "RACE kernel=racy_kernel symbol=_Z11racy_kernelPi dispatch=3 "
    "type=LDS access=read reg=64 wave=1 lane=0 wg=0,0,0 conflict=unknown\n"
    "Race on LDS byte 64 [workgroup (0, 0, 0), wave 1, lane 0]: read-after-write (RAW).\n"
    "  Current access: read at PC 0x1c8.\n"
    "  Conflict: transfer from VGPRs into LDS at PC 0x1a4, wave 0.\n"
    "  Completion for wave 0 is not guaranteed; pending counters: dscnt.\n"
    "  The detector observed no synchronization between waves 0 and 1 for this access.\n"
    "  Wave 0 arrived at the barrier at PC 0x1b0 (s_barrier_signal -1) with this access in "
    "flight, so that barrier does not order it. Wait for dscnt before the barrier.\n"
    "       PC     Instruction\n"
    "  ==>  0x1a4  ds_store_b32 v0, v1  ; <-- wave 0\n"
    "       Execution trace below is for wave 1.\n"
    "       0x1b0  s_barrier_signal -1\n"
    "       0x1b4  s_barrier_wait -1\n"
    "  ==>  0x1c8  ds_load_b32 v2, v0  ; <-- wave 1 lane 0\n"
    "END_RACE\n";

std::vector<RaceRecord> barrierRaceRecords() {
  RaceLogParseResult parsed = parse(kBarrierRaceLog);
  EXPECT_TRUE(parsed.ok()) << parsed.error;
  return std::move(parsed.records);
}

TEST(RaceLogBarrierTest, FindsTheBarrierLine) {
  const std::vector<RaceRecord> records = barrierRaceRecords();
  ASSERT_EQ(records.size(), 1u);
  EXPECT_EQ(barrierLine(records.front()),
            "  Wave 0 arrived at the barrier at PC 0x1b0 (s_barrier_signal -1) with this access in "
            "flight, so that barrier does not order it. Wait for dscnt before the barrier.");
  EXPECT_EQ(barrierLine(validRaceRecords().front()), "");
}

TEST(RaceLogBarrierTest, MatchesTheBarrierItsWaveAndTheCountersToWaitFor) {
  const RaceExpectation expected{.type = "LDS",
                                 .access = "read",
                                 .wave = 1,
                                 .producer = "ds_store_b32",
                                 .between = "s_barrier_wait",
                                 .consumer = "ds_load_b32",
                                 .barrier = "s_barrier_signal -1",
                                 .barrier_wave = 0,
                                 .barrier_wait = "dscnt"};
  const RaceExpectationMatchResult matched = matchRaceExpectation(barrierRaceRecords(), expected);
  EXPECT_TRUE(matched.ok()) << matched.message();
}

// The barrier line does not disturb the marked rows of the trace.
TEST(RaceLogBarrierTest, TheTraceSectionsAreUnaffected) {
  const TraceSections trace = parseTrace(barrierRaceRecords().front());
  EXPECT_EQ(trace.marker_count, 2u);
  EXPECT_EQ(trace.producer, "ds_store_b32 v0, v1  ; <-- wave 0");
  EXPECT_EQ(trace.consumer, "ds_load_b32 v2, v0  ; <-- wave 1 lane 0");
}

TEST(RaceLogBarrierTest, ReportsAWrongBarrierWaveOrCounter) {
  const std::vector<RaceRecord> records = barrierRaceRecords();
  expectMatchError(matchRaceExpectation(records, {.barrier = "s_barrier_wait -1"}),
                   "does not show the barrier 's_barrier_wait -1'");
  // The instruction is matched whole: a mnemonic alone, or another operand,
  // is not the barrier the line shows.
  expectMatchError(matchRaceExpectation(records, {.barrier = "s_barrier_signal"}),
                   "does not show the barrier 's_barrier_signal'");
  expectMatchError(matchRaceExpectation(records, {.barrier = "s_barrier_signal -3"}),
                   "does not show the barrier 's_barrier_signal -3'");
  expectMatchError(matchRaceExpectation(records, {.barrier_wave = 1}), "does not name wave 1");
  expectMatchError(matchRaceExpectation(records, {.barrier_wait = "lgkmcnt"}),
                   "does not say to wait for 'lgkmcnt'");
  // The counters are matched whole: "cnt" is not a counter the line names.
  expectMatchError(matchRaceExpectation(records, {.barrier_wait = "cnt"}),
                   "does not say to wait for 'cnt'");
}

TEST(RaceLogBarrierTest, RequiresTheLineWhenABarrierIsExpected) {
  const std::vector<RaceRecord> records = validRaceRecords();
  expectMatchError(matchRaceExpectation(records, {.barrier = "s_barrier"}),
                   "report names no barrier the conflicting access crossed in flight");
  expectMatchError(matchRaceExpectation(records, {.barrier_wave = 0}),
                   "report names no barrier the conflicting access crossed in flight");
  expectMatchError(matchRaceExpectation(records, {.barrier_wait = "dscnt"}),
                   "report names no barrier the conflicting access crossed in flight");
}

TEST(RaceLogBarrierTest, NoBarrierRejectsAReportThatNamesOne) {
  EXPECT_TRUE(matchRaceExpectation(validRaceRecords(), {.no_barrier = true}).ok());
  expectMatchError(matchRaceExpectation(barrierRaceRecords(), {.no_barrier = true}),
                   "report names a barrier, expected none");
}

// An expectation cannot ask for a barrier and for none.
TEST(RaceLogBarrierTest, NoBarrierCannotBeCombinedWithABarrierToExpect) {
  for (const RaceExpectation &expected :
       {RaceExpectation{.barrier = "s_barrier_signal -1", .no_barrier = true},
        RaceExpectation{.barrier_wave = 0, .no_barrier = true},
        RaceExpectation{.barrier_wait = "dscnt", .no_barrier = true}}) {
    for (const std::vector<RaceRecord> &records : {barrierRaceRecords(), validRaceRecords()}) {
      for (const FindingCount findings : {FindingCount::One, FindingCount::OneOrMore}) {
        RaceExpectation counted = expected;
        counted.findings = findings;
        const RaceExpectationMatchResult matched = matchRaceExpectation(records, counted);
        ASSERT_EQ(matched.errors.size(), 1u);
        EXPECT_EQ(matched.errors.front(),
                  "expectation sets no_barrier together with a barrier to expect");
      }
    }
  }
}

// Every alternative is checked before any is matched, so a mistake in one is
// reported whichever alternative the report matches and in either order.
TEST(RaceLogBarrierTest, RejectsAnInvalidAlternativeBesideOneThatMatches) {
  const std::vector<RaceRecord> records = validRaceRecords();
  const RaceExpectation matching{.type = "VGPR", .no_barrier = true};
  ASSERT_TRUE(matchRaceExpectation(records, matching).ok());
  const RaceExpectation contradictory{.type = "LDS", .barrier_wave = 0, .no_barrier = true};
  const RaceExpectation bad_wave{.type = "LDS", .barrier_wave = -2};

  const RaceExpectation contradictory_last[] = {matching, contradictory};
  RaceExpectationMatchResult matched = matchAnyRaceExpectation(records, contradictory_last);
  ASSERT_EQ(matched.errors.size(), 1u);
  EXPECT_EQ(matched.errors.front(), "alternative 2 is invalid: expectation sets no_barrier "
                                    "together with a barrier to expect");

  const RaceExpectation contradictory_first[] = {contradictory, matching};
  matched = matchAnyRaceExpectation(records, contradictory_first);
  ASSERT_EQ(matched.errors.size(), 1u);
  EXPECT_EQ(matched.errors.front(), "alternative 1 is invalid: expectation sets no_barrier "
                                    "together with a barrier to expect");

  const RaceExpectation bad_wave_last[] = {matching, bad_wave};
  matched = matchAnyRaceExpectation(records, bad_wave_last);
  ASSERT_EQ(matched.errors.size(), 1u);
  EXPECT_EQ(matched.errors.front(),
            "alternative 2 is invalid: barrier_wave must be a wave, or -1 for any");

  const RaceExpectation valid_pair[] = {matching, {.type = "LDS", .no_barrier = true}};
  EXPECT_TRUE(matchAnyRaceExpectation(records, valid_pair).ok());
}

// A negative wave other than -1, which means any, is a mistake in the
// expectation, not a wave to leave unchecked.
TEST(RaceLogBarrierTest, RejectsAnInvalidBarrierWave) {
  for (const FindingCount findings : {FindingCount::One, FindingCount::OneOrMore}) {
    const RaceExpectationMatchResult matched =
        matchRaceExpectation(barrierRaceRecords(), {.findings = findings, .barrier_wave = -2});
    ASSERT_EQ(matched.errors.size(), 1u);
    EXPECT_EQ(matched.errors.front(), "barrier_wave must be a wave, or -1 for any");
  }
  EXPECT_TRUE(matchRaceExpectation(barrierRaceRecords(), {.barrier_wave = -1}).ok());
}

// When several reports are allowed, no_barrier covers every one of them, not
// only the one that matches the rest of the expectation.
TEST(RaceLogBarrierTest, NoBarrierCoversEveryReportOfTheRun) {
  const RaceExpectation expected{.findings = FindingCount::OneOrMore, .no_barrier = true};
  std::vector<RaceRecord> records = validRaceRecords();
  records.push_back(records.front());
  EXPECT_TRUE(matchRaceExpectation(records, expected).ok());
  for (const bool barrier_first : {false, true}) {
    std::vector<RaceRecord> mixed = validRaceRecords();
    mixed.insert(barrier_first ? mixed.begin() : mixed.end(), barrierRaceRecords().front());
    expectMatchError(matchRaceExpectation(mixed, expected),
                     "a report names a barrier, expected none in any");
  }
}

// Unset, the fields check nothing, so existing expectations match either kind.
TEST(RaceLogBarrierTest, UnsetFieldsAreNotChecked) {
  EXPECT_TRUE(matchRaceExpectation(barrierRaceRecords(), {.type = "LDS"}).ok());
  EXPECT_TRUE(matchRaceExpectation(validRaceRecords(), {.type = "VGPR"}).ok());
}

} // namespace
} // namespace rocjitsu::test
