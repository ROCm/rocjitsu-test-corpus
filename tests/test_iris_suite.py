# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

import ast
import os
import subprocess
import sys

import pytest

from corpus.iris.cases import CASES, inventory
from corpus.iris.source import source_directory
from support.define_contracts import RunContext, TargetSpec
from test_corpus import _annotate_suite_shards
from test_suites import iris


def test_unique_case_names():
    assert len(CASES) == len(list(inventory()))


def test_upstream_registrations():
    if "IRIS_SOURCE_DIR" not in os.environ:
        pytest.skip("set IRIS_SOURCE_DIR to audit the upstream registrations")
    upstream = source_directory() / "benchmark"
    registered = set()
    for path in upstream.glob("*/bench_*.py"):
        for node in ast.parse(path.read_text()).body:
            if isinstance(node, ast.FunctionDef) and any(
                ast.unparse(decorator) == "bench.register"
                for decorator in node.decorator_list
            ):
                registered.add((f"{path.parent.name}.{path.stem}", node.name))
    assert registered
    assert registered == {(case.module, case.function) for case in CASES.values()}


def test_missing_source_fails_before_gpu_launch(monkeypatch, tmp_path):
    monkeypatch.delenv("IRIS_SOURCE_DIR", raising=False)
    run = subprocess.run(
        [
            sys.executable, str(iris.ROOT / "run.py"),
            "--target", "gfx950",
            "--case", "ccl.all_reduce.iris.two_shot",
            "--output", str(tmp_path / "result.json"),
        ],
        capture_output=True,
        text=True,
    )
    assert run.returncode == 2
    assert "Set IRIS_SOURCE_DIR" in run.stderr


@pytest.mark.parametrize(
    "change",
    [
        {"skipped": True},
        {"world_size": 1},
        {"params": {}},
        {"benchmark": "other"},
        {"local_times_ms": []},
        {"gpu_time_ms": float("nan")},
        {"gpu_time_ms": 0},
        {"min_time_ms": -1},
        {"min_time_ms": 0.6},
    ],
)
def test_reject_invalid_results(change):
    case = CASES["ccl.all_reduce.iris.two_shot"]
    row = dict(
        benchmark=case.function,
        params={k: str(v) for k, v in case.axes.items()},
        world_size=2,
        gpu_time_ms=0.5,
        min_time_ms=0.4,
        local_times_ms=[0.4],
    )
    case.validate([row])
    with pytest.raises(ValueError):
        case.validate([dict(row, **change)])
    with pytest.raises(ValueError):
        case.validate([])


def test_successful_wrapper_must_produce_a_fresh_record(tmp_path):
    case = iris.discover(TargetSpec("gfx1250"), ())[0]
    context = RunContext(
        repo_root=tmp_path,
        artifact_directory=tmp_path,
        skip_all_runs=False,
        run_wrapper="true",
    )
    result = tmp_path / "iris" / case.target / case.run["name"] / "result.json"
    result.parent.mkdir(parents=True)
    result.write_text("[]")
    with pytest.raises(RuntimeError, match="produced no benchmark record"):
        iris.run(case, iris.build(case, context, None), context)
    assert not result.exists()


def test_copy_engines_share_the_guest_gpu_worker():
    cases = iris.discover(TargetSpec("gfx950"), ())
    names = {
        "ops.all_gather_matmul_copy_engine_host",
        "ops.all_gather_matmul_copy_engine_device",
    }
    selected = [case for case in cases if case.run["name"] in names]
    assert len(selected) == 2
    shards = _annotate_suite_shards(selected, worker_groups=2)
    assert len({case.metadata["suite_shard"] for case in shards}) == 1
