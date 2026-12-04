#!/usr/bin/env python3
# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Run numerical RCCL checks on two ranks attached to the same rocjitsu daemon."""

import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import tempfile
import time

COLLECTIVES = ("AllReduce", "Broadcast", "AllGather", "ReduceScatter", "SendRecv")
VISIBILITY_VARIABLES = (
    "HIP_VISIBLE_DEVICES",
    "ROCR_VISIBLE_DEVICES",
    "CUDA_VISIBLE_DEVICES",
)
RANK_TIMEOUT_SECONDS = 145


@contextlib.contextmanager
def managed_signals():
    # Only raise at explicit checkpoints. A signal during Popen, ExitStack
    # registration or teardown must never strand a child in its own session.
    received = None

    def record(signum, _frame):
        nonlocal received
        received = signum

    def check():
        if received is not None:
            raise SystemExit(128 + received)

    with contextlib.ExitStack() as stack:
        for signum in (signal.SIGINT, signal.SIGTERM):
            previous = signal.signal(signum, record)
            stack.callback(signal.signal, signum, previous)
        yield check
        check()


@contextlib.contextmanager
def process(command, **kwargs):
    child = subprocess.Popen(command, start_new_session=True, **kwargs)
    try:
        yield child
    finally:
        # Once the leader is reaped, its PID can identify an unrelated group.
        if child.poll() is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(child.pid, signal.SIGKILL)
                child.wait(timeout=5)


def print_rank_logs(ranks):
    for rank, (_, path) in enumerate(ranks):
        print(f"Rank {rank}:\n{path.read_text(errors='replace')}", flush=True)


def wait_for_ranks(ranks, cases, check):
    deadline = time.monotonic() + RANK_TIMEOUT_SECONDS
    pending = dict(enumerate(ranks))
    while pending:
        check()
        for rank, (child, path) in list(pending.items()):
            status = child.poll()
            if status is None:
                continue
            passed = re.findall(
                r"^\[\s*OK\s*\] RcclTest\.(\w+)",
                path.read_text(errors="replace"),
                re.MULTILINE,
            )
            if status != 0 or sorted(passed) != sorted(cases):
                raise RuntimeError(f"rank {rank} exited {status}, passed {passed}")
            del pending[rank]
        if pending:
            if time.monotonic() >= deadline:
                raise TimeoutError(f"timed out waiting for ranks {list(pending)}")
            time.sleep(0.05)


def run(args, root, check):
    env = {
        key: value
        for key, value in os.environ.items()
        if key not in VISIBILITY_VARIABLES and not key.startswith("GTEST_")
    }
    env["ROCJITSU_RUNTIME_DIR"] = str(root / "runtime")
    paths = subprocess.check_output(
        [args.rocjitsu, "paths", "--json"], env=env, text=True, timeout=5
    )
    endpoint = json.loads(paths)["daemon_socket"]
    check()
    with process(
        [args.rocjitsu, "--daemon", "--config", args.config], env=env
    ) as daemon:
        deadline = time.monotonic() + 25
        with socket.socket(socket.AF_UNIX) as probe:
            while True:
                check()
                try:
                    probe.connect(endpoint)
                    break
                except (FileNotFoundError, ConnectionRefusedError):
                    if daemon.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError(
                            "daemon exited or timed out before accepting connections"
                        )
                    time.sleep(0.05)

        cases = COLLECTIVES if args.case == "AllCasesInOneSession" else (args.case,)
        selection = ":".join(f"RcclTest.{case}" for case in cases)
        with contextlib.ExitStack() as stack:
            ranks = []
            # Report both logs after the process contexts have stopped and
            # reaped all ranks, even if one failed while its peer was waiting.
            stack.callback(print_rank_logs, ranks)
            for rank in range(2):
                check()
                path = root / f"rank{rank}.log"
                log = stack.enter_context(path.open("wb"))
                command = [
                    args.rocjitsu,
                    "--attach",
                    "default",
                    "--config",
                    args.config,
                    "--",
                    args.rank,
                    f"--rank={rank}",
                    "--world-size=2",
                    f"--shared-dir={root}",
                    f"--gtest_filter={selection}",
                ]
                rank_env = dict(
                    env,
                    HIP_VISIBLE_DEVICES=str(rank),
                    NCCL_P2P_DISABLE="1",
                    NCCL_SHM_DISABLE="1",
                    HSA_NO_SCRATCH_RECLAIM="1",
                    NCCL_SOCKET_NTHREADS="1",
                    NCCL_NSOCKS_PERTHREAD="1",
                    NCCL_SOCKET_IFNAME="lo",
                )
                child = stack.enter_context(
                    process(command, stdout=log, stderr=subprocess.STDOUT, env=rank_env)
                )
                ranks.append((child, path))
            wait_for_ranks(ranks, cases, check)
        daemon.terminate()
        if daemon.wait(timeout=10) != 0 or Path(endpoint).exists():
            raise RuntimeError("daemon failed to shut down cleanly")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rocjitsu", type=Path)
    parser.add_argument("config", type=Path)
    parser.add_argument("rank", type=Path)
    parser.add_argument("case", choices=(*COLLECTIVES, "AllCasesInOneSession"))
    args = parser.parse_args(argv)
    with managed_signals() as check, tempfile.TemporaryDirectory(
        prefix="rj-rccl-"
    ) as directory:
        run(args, Path(directory), check)


if __name__ == "__main__":
    main()
