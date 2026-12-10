# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Cases that run with a plugin profile, and the performance-v3 race cells."""

from __future__ import annotations

import json
import tomllib
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

import pytest
from support import benchmark_runner as harness

from benchmarks import runner

SUITES = Path(__file__).resolve().parents[1] / "benchmarks/suites"


def test_performance_v3_is_v2_plus_race_copies_of_existing_cells() -> None:
    v2 = tomllib.loads((SUITES / "performance-v2.toml").read_text())
    v3 = tomllib.loads((SUITES / "performance-v3.toml").read_text())
    for setting in ("warmups", "samples", "timeout_seconds"):
        assert v3[setting] == v2[setting]
    plain, race = v3["cases"][: len(v2["cases"])], v3["cases"][len(v2["cases"]) :]
    assert plain == v2["cases"]
    assert len(race) == 4

    v2_cases = {case["id"]: case for case in v2["cases"]}
    for case in race:
        original = v2_cases[case["id"].removesuffix(".race")]
        assert case["plugin_profile"] == "race"
        assert case["suite"] == "Race Detector"
        assert case["thread_policies"] == ["default"]
        assert len(case["targets"]) == 1 and case["targets"][0] in original["targets"]
        for field in ("workload", "operation", "params"):
            assert case[field] == original[field]

    matrix = runner.select_matrix(runner.load_manifest(SUITES / "performance-v3.toml"))
    assert len(matrix) == 70
    # Within each target/policy group, plugin cells run after the plain cells.
    for target, policy in {(cell.target, cell.thread_policy) for cell in matrix}:
        profiles = [
            cell.definition.plugin_profile
            for cell in matrix
            if (cell.target, cell.thread_policy) == (target, policy)
        ]
        assert profiles == sorted(profiles, key=lambda profile: profile != "none")


def test_unknown_case_plugin_profile_is_rejected(tmp_path: Path) -> None:
    manifest = tmp_path / "invalid.toml"
    manifest.write_text(
        (SUITES / "smoke.toml").read_text() + '\nplugin_profile = "bogus"\n'
    )
    with pytest.raises(runner.RunnerError, match="unknown plugin profile 'bogus'"):
        runner.load_manifest(manifest)


def _race_copy(ctx: SimpleNamespace) -> None:
    plain = replace(ctx.suite.cases[0], targets=("gfx950",), thread_policies=("default",))
    race = replace(plain, id=f"{plain.id}.race", plugin_profile="race")
    ctx.suite = replace(ctx.suite, cases=(plain, race), targets=("gfx950",))


def test_case_plugin_profile_configures_only_that_cell(
    runner_context: SimpleNamespace,
) -> None:
    _race_copy(runner_context)
    output, raw = harness.run_harness(
        runner_context, runner.select_matrix(runner_context.suite), "mixed", samples=1
    )
    plain, race = raw["benchmark_results"]
    assert "plugin_profile" not in plain
    assert race["plugin_profile"] == "race"
    assert race["status"] == "completed"

    plain_config = json.loads(harness.artifact(output, plain, "config.json").read_text())
    assert "plugins" not in plain_config
    race_config = json.loads(harness.artifact(output, race, "config.json").read_text())
    assert race_config["plugins"] == {"race": {}}
    assert race_config["require_all_plugins"] is True
    assert race_config["wait_checking"] == "on"
    assert harness.artifact(output, race, "plugins/race.log").is_file()


def test_case_plugin_profile_requires_its_plugin_binary(
    runner_context: SimpleNamespace,
) -> None:
    _race_copy(runner_context)
    (runner_context.build / "librocjitsu_plugin_race.so").unlink()
    with pytest.raises(runner.RunnerError, match="missing race plugin"):
        harness.run_harness(
            runner_context, runner.select_matrix(runner_context.suite), "missing"
        )


def test_suite_plugin_profile_cannot_override_case_profiles(
    runner_context: SimpleNamespace,
) -> None:
    _race_copy(runner_context)
    with pytest.raises(runner.RunnerError, match="cannot be combined"):
        harness.run_harness(
            runner_context,
            runner.select_matrix(runner_context.suite),
            "conflict",
            plugin_profile="logging",
        )
    assert not (runner_context.root / "conflict").exists()
