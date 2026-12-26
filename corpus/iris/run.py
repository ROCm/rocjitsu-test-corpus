# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Run one corpus point inside a rocjitsu daemon or a stock-driver guest."""

import argparse
import json
import multiprocessing
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from cases import CASES
from source import source_directory


def check_devices(target, ranks):
    import torch

    if torch.cuda.device_count() < ranks:
        raise RuntimeError(
            f"Iris needs {ranks} GPUs, found {torch.cuda.device_count()}"
        )
    for device in range(ranks):
        arch = torch.cuda.get_device_properties(device).gcnArchName.split(":")[0]
        if arch != target:
            raise RuntimeError(f"rank {device} has {arch}, expected {target}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", required=True)
    parser.add_argument("--case", required=True, choices=CASES)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    case = CASES[args.case]
    if args.target not in case.targets:
        parser.error(f"{case.name} requires one of {case.targets}")
    try:
        sources = source_directory()
    except ValueError as exc:
        parser.error(str(exc))

    # Release Torch and the probing process's device contexts before starting workers.
    probe = multiprocessing.get_context("spawn").Process(
        target=check_devices, args=(args.target, case.axes["num_ranks"])
    )
    probe.start()
    probe.join()
    if probe.exitcode != 0:
        raise RuntimeError(f"device check failed for {case.name} on {args.target}")

    env = os.environ.copy()
    env["PYTHONPATH"] = os.pathsep.join(
        filter(None, (str(sources), env.get("PYTHONPATH")))
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent) as directory:
        result = Path(directory) / "result.json"
        command = [
            sys.executable,
            "-m",
            "benchmark." + case.module,
            "--benchmark_filter=^" + case.function + "$",
            "--benchmark_format=json",
            "--benchmark_out=" + str(result.resolve()),
            "--n_warmup=0",
            "--n_repeat=1",
            "--heap_size=134217728",
            *(f"--axis_{key}={value}" for key, value in case.axes.items()),
        ]
        if "copy_engine" in case.function:
            command.append("--engines=sdma")
        subprocess.run(command, cwd=sources, env=env, check=True)
        case.validate(json.loads(result.read_text()))
        result.replace(args.output)


if __name__ == "__main__":
    main()
