# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Locate the upstream Iris tree supplied by the worker environment."""

import os
from pathlib import Path
import subprocess


def source_directory() -> Path:
    configured = os.environ.get("IRIS_SOURCE_DIR")
    if not configured:
        raise ValueError("Set IRIS_SOURCE_DIR to the pinned ROCm/iris source tree")
    source = Path(configured).resolve()
    if not (source / "benchmark/ccl/bench_all_reduce.py").is_file() or not (
        source / "iris/bench/_runner.py"
    ).is_file():
        raise ValueError(
            f"IRIS_SOURCE_DIR is missing the Iris benchmarks or runtime: {source}"
        )

    # Guest images can stage a git archive of the pin during preparation.
    if (source / ".git").exists():
        expected = Path(__file__).with_name("revision.txt").read_text().strip()
        actual = subprocess.check_output(
            ["git", "-C", str(source), "rev-parse", "HEAD"], text=True
        ).strip()
        if actual != expected:
            raise ValueError(f"IRIS_SOURCE_DIR is at {actual}, expected {expected}")
    return source
