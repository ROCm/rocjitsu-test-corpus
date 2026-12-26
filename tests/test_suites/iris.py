# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Iris multi-GPU collective, fused operator and application benchmarks."""

from pathlib import Path
import shlex
import subprocess
import sys

from corpus.iris.cases import CASES
from support.define_contracts import BuildResult, CorpusCase


ROOT = Path(__file__).resolve().parents[2] / "corpus" / "iris"


def default_config_files():
    return (ROOT / "cases.py",)


def load_target_configs(config_files):
    return list(config_files)


def discover(target, _configs):
    return [
        CorpusCase(
            id=f"iris.{target.target}.{case.name}",
            suite="iris",
            target=target.target,
            collection=case.module.split(".")[0],
            backend="hip",
            path=ROOT / "run.py",
            build={},
            run={"name": case.name},
            metadata={"name": case.name},
            selector_names=(case.name, case.module, f"ranks{case.axes['num_ranks']}"),
        )
        for case in CASES.values()
        if target.target in case.targets
    ]


def build(case, _context, _state):
    return BuildResult(build_dir=None, executable_path=case.path)


def run(case, build_result, context):
    if context.skip_all_runs:
        return
    directory = context.artifact_directory / "iris" / case.target / case.run["name"]
    directory.mkdir(parents=True, exist_ok=True)
    result_path = directory / "result.json"
    result_path.unlink(missing_ok=True)
    command = [
        *shlex.split(context.run_wrapper or ""),
        context.iris_python or sys.executable,
        str(build_result.executable_path),
        "--target",
        case.target,
        "--case",
        case.run["name"],
        "--output",
        str(result_path),
    ]
    with (directory / "run.log").open("w") as log:
        status = subprocess.run(
            command, stdout=log, stderr=subprocess.STDOUT
        ).returncode
    if status:
        raise RuntimeError(
            f"{case.id} exited with {status}; see {directory / 'run.log'}"
        )
    if not result_path.is_file():
        raise RuntimeError(
            f"{case.id} produced no benchmark record; see {directory / 'run.log'}"
        )
