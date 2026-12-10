# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Per-case plugin profile selection, config materialization, and performance-v3 tests."""

from __future__ import annotations

import io
import json
import tomllib
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import pytest
from support import benchmark_runner as harness

from benchmarks import runner

ROOT = Path(__file__).resolve().parents[1]


def test_performance_v3_preserves_v2_and_adds_four_race_cells() -> None:
    v2_raw = tomllib.loads((ROOT / "benchmarks/suites/performance-v2.toml").read_text())
    v3_raw = tomllib.loads((ROOT / "benchmarks/suites/performance-v3.toml").read_text())
    assert v3_raw["name"] == "performance-v3"
    for setting in ("warmups", "samples", "timeout_seconds"):
        assert v3_raw[setting] == v2_raw[setting]
    assert len(v3_raw["cases"]) == len(v2_raw["cases"])
    for v2_case, v3_case in zip(v2_raw["cases"], v3_raw["cases"], strict=True):
        stripped = dict(v3_case)
        stripped.pop("plugin_profiles", None)
        stripped.pop("plugin_profile_overrides", None)
        assert stripped == v2_case

    v2 = runner.load_manifest(ROOT / "benchmarks/suites/performance-v2.toml")
    v3 = runner.load_manifest(ROOT / "benchmarks/suites/performance-v3.toml")
    v2_matrix = runner.select_matrix(v2)
    v3_matrix = runner.select_matrix(v3)
    assert len(v2_matrix) == 66
    assert len(v3_matrix) == 70
    assert len({(c.case, c.target, c.thread_policy) for c in v3_matrix}) == 70

    plain_v3 = [c for c in v3_matrix if c.plugin_profile == "none"]
    assert [(c.case, c.target, c.thread_policy) for c in plain_v3] == [
        (c.case, c.target, c.thread_policy) for c in v2_matrix
    ]

    race_v3 = [c for c in v3_matrix if c.plugin_profile == "race"]
    assert [(c.case, c.target, c.thread_policy, c.suite) for c in race_v3] == [
        (
            "tensile.bf16_streamk_4096x4096x4096.race",
            "gfx950",
            "default",
            "Race Detector",
        ),
        (
            "triton.persistent_1024x4096x4096.race",
            "gfx1250",
            "default",
            "Race Detector",
        ),
        (
            "tensile.bf16_subtile_4096x4096x4096.race",
            "gfx1250",
            "default",
            "Race Detector",
        ),
        (
            "full_tensile.valu_3072x2048x1024.race",
            "gfx1201",
            "default",
            "Race Detector",
        ),
    ]
    assert all(c.name.endswith(" (race detector)") for c in race_v3)


def test_per_case_plugin_profiles_and_overrides_expand_without_explosion(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    manifest = tmp_path / "plugins.toml"
    manifest.write_text(
        'name = "mixed"\nwarmups = 0\nsamples = 1\ntimeout_seconds = 60\n'
        '[[cases]]\nid = "copy.small"\nworkload = "copy"\nsuite = "Custom"\n'
        'name = "Copy"\noperation = "Copy"\nparams = { dtype = "fp32" }\n'
        'targets = ["gfx950", "gfx1250"]\nthread_policies = ["default", "single"]\n'
        'plugin_profile_overrides = { gfx1250 = { default = ["none", "race"] } }\n'
    )
    suite = runner.load_manifest(manifest)
    matrix = runner.select_matrix(suite)
    assert [(c.case, c.target, c.thread_policy, c.plugin_profile) for c in matrix] == [
        ("copy.small", "gfx950", "default", "none"),
        ("copy.small", "gfx950", "single", "none"),
        ("copy.small", "gfx1250", "default", "none"),
        ("copy.small.race", "gfx1250", "default", "race"),
        ("copy.small", "gfx1250", "single", "none"),
    ]
    # Filter by emitted suffixed case ID selects only that plugin cell.
    race_only = runner.select_matrix(suite, cases=("copy.small.race",))
    assert [(c.case, c.target, c.thread_policy, c.plugin_profile) for c in race_only] == [
        ("copy.small.race", "gfx1250", "default", "race"),
    ]
    assert runner.main(["--manifest", str(manifest), "--list"]) == 0
    assert capsys.readouterr().out.splitlines() == [
        "copy.small\tgfx950\tdefault",
        "copy.small\tgfx950\tsingle",
        "copy.small\tgfx1250\tdefault",
        "copy.small.race\tgfx1250\tdefault",
        "copy.small\tgfx1250\tsingle",
    ]


@pytest.mark.parametrize(
    "extra_toml,match",
    [
        ('plugin_profiles = []', "plugin_profiles"),
        ('plugin_profiles = ["unknown"]', "unknown plugin profile"),
        ('plugin_profiles = ["race", "race"]', "duplicates"),
        ('plugin_profile_overrides = []', "plugin_profile_overrides"),
        ('plugin_profile_overrides = { gfx1250 = { default = ["race"] } }', "declared case target"),
        ('plugin_profile_overrides = { gfx950 = {} }', "non-empty table"),
        ('plugin_profile_overrides = { gfx950 = { single = ["race"] } }', "supported thread policy"),
        ('plugin_profile_overrides = { gfx950 = { default = ["bogus"] } }', "unknown plugin profile"),
        ('plugin_profile_overrides = { gfx950 = { default = ["none", "none"] } }', "duplicates"),
    ],
)
def test_invalid_plugin_profile_declarations_rejected(
    tmp_path: Path, extra_toml: str, match: str
) -> None:
    manifest = tmp_path / "invalid.toml"
    manifest.write_text(
        (runner.BENCHMARK_ROOT / "suites/smoke.toml").read_text()
        + f"\n{extra_toml}\n"
    )
    with pytest.raises(runner.RunnerError, match=match):
        runner.load_manifest(manifest)


def test_colliding_emitted_case_id_rejected(tmp_path: Path) -> None:
    manifest = tmp_path / "collide.toml"
    manifest.write_text(
        'name = "collide"\nwarmups = 0\nsamples = 1\ntimeout_seconds = 60\n'
        '[[cases]]\nid = "copy.small"\nworkload = "copy"\nsuite = "Custom"\n'
        'name = "Copy"\noperation = "Copy"\nparams = { dtype = "fp32" }\n'
        'targets = ["gfx950"]\nthread_policies = ["default"]\n'
        'plugin_profiles = ["none", "race"]\n'
        '[[cases]]\nid = "copy.small.race"\nworkload = "copy"\nsuite = "Custom"\n'
        'name = "Copy collision"\noperation = "Copy"\nparams = { dtype = "fp32" }\n'
        'targets = ["gfx950"]\nthread_policies = ["default"]\n'
    )
    with pytest.raises(runner.RunnerError, match="duplicate emitted case ID"):
        runner.load_manifest(manifest)


def test_mixed_plugin_suite_run_materializes_configs_and_metadata(
    runner_context: SimpleNamespace,
) -> None:
    ctx = runner_context
    case = replace(
        ctx.suite.cases[0],
        targets=("gfx950",),
        thread_policies=("default",),
        plugin_profiles=("none", "race"),
    )
    ctx.suite = replace(ctx.suite, cases=(case,), targets=("gfx950",))
    matrix = runner.select_matrix(ctx.suite)
    progress = io.StringIO()
    output, raw = harness.run_harness(
        ctx, matrix, "mixed-run", samples=1, progress=progress
    )
    rows = raw["benchmark_results"]
    assert len(rows) == 2
    plain, race = rows
    assert plain["id"] == case.id
    assert plain["suite"] == case.suite
    assert plain["name"] == case.name
    assert "plugin_profile" not in plain
    assert race["id"] == f"{case.id}.race"
    assert race["suite"] == "Race Detector"
    assert race["name"] == f"{case.name} (race detector)"
    assert race["plugin_profile"] == "race"
    assert race["status"] == "completed"

    plain_cfg = json.loads(harness.artifact(output, plain, "config.json").read_text())
    assert "plugins" not in plain_cfg
    assert "require_all_plugins" not in plain_cfg

    race_cfg = json.loads(harness.artifact(output, race, "config.json").read_text())
    assert race_cfg["wait_checking"] == "on"
    assert race_cfg["require_all_plugins"] is True
    assert race_cfg["plugins"] == {"race": {}}
    assert harness.artifact(output, race, "plugins/race.log").is_file()

    lines = progress.getvalue().splitlines()
    assert "plugin=per-case" in lines[0]
    assert "plugin=race" in lines[3]


def test_suite_wide_plugin_profile_conflicts_with_manifest_plugin_profiles(
    runner_context: SimpleNamespace,
) -> None:
    ctx = runner_context
    case = replace(
        ctx.suite.cases[0],
        targets=("gfx950",),
        thread_policies=("default",),
        plugin_profiles=("none", "race"),
    )
    ctx.suite = replace(ctx.suite, cases=(case,), targets=("gfx950",))
    matrix = runner.select_matrix(ctx.suite)
    with pytest.raises(runner.RunnerError, match="cannot combine suite-wide"):
        harness.run_harness(ctx, matrix, "conflict", plugin_profile="logging")
    assert not (ctx.root / "conflict").exists()


def test_validate_build_checks_manifest_declared_plugin_binaries(
    runner_context: SimpleNamespace,
) -> None:
    ctx = runner_context
    (ctx.build / "librocjitsu_plugin_race.so").unlink()
    case = replace(
        ctx.suite.cases[0],
        targets=("gfx950",),
        thread_policies=("default",),
        plugin_profiles=("none", "race"),
    )
    ctx.suite = replace(ctx.suite, cases=(case,), targets=("gfx950",))
    matrix = runner.select_matrix(ctx.suite)
    with pytest.raises(runner.RunnerError, match="missing race plugin"):
        harness.run_harness(ctx, matrix, "missing-race-so")
    assert not (ctx.root / "missing-race-so").exists()
