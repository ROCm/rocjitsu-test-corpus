#!/usr/bin/env python3
# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

"""Run one system workload with a fresh output directory and the selected rocjitsu build."""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def check_peer_effects(output, server, config, runs):
    node = next(node for node in json.loads(config.read_text())["system"]["nodes"] if node["id"] == "node0")
    ids = {}
    for gpu in node["gpus"]:
        location = gpu["location_id"]
        ids[f"0000:{location >> 8:02x}:{(location >> 3) & 31:02x}.{location & 7}"] = gpu["gpu_id"]
    if len(ids) != 2:
        raise RuntimeError(f"Expected two distinct PCI functions in {config}")

    guest = (output / "guest.log").read_text(errors="replace").lower()
    atomic_checks = re.findall(
        r"^host-atomics: requester=([0-9a-f:.]+) cas32=match,mismatch fetch-add64 result=pass$",
        guest, re.M,
    )
    atomics = Counter(atomic_checks)
    if atomics != Counter({bdf: runs for bdf in ids}):
        raise RuntimeError(
            f"Expected {runs} host-atomics checks for each GPU, got {atomics} in {output}/guest.log. "
            "Regenerate old guest images to exercise both CAS outcomes."
        )
    ports = r"requester=([0-9a-f:.]+) owner=([0-9a-f:.]+)"
    reads = re.findall(r"^peer-read: " + ports + r" first=(0x[0-9a-f]+) result=pass$", guest, re.M)
    writes = re.findall(r"^peer-write: " + ports + r" address=(0x[0-9a-f]+)$", guest, re.M)
    directed = Counter((src, dst) for src, dst, _ in reads)
    if directed != Counter({(src, dst): runs for src in ids for dst in ids if src != dst}):
        raise RuntimeError(f"Unexpected peer-read functions or run counts {directed} in {output}")
    if len(writes) != runs or any((src, dst) not in directed for src, dst, _ in writes):
        raise RuntimeError(f"Unexpected peer-write functions or run counts {writes} in {output}")

    expected = Counter()
    for src, dst, address in reads:
        first = int(address, 16)
        if first % 4096 != 4088:
            raise RuntimeError(f"First peer read at {first:#x} does not straddle a page boundary")
        for page in (0, 4096):
            for offset in (0, 4, 8, 12):
                expected[ids[src], ids[dst], "read", first + page + offset, 4] += 1
    for src, dst, address in writes:
        expected[ids[src], ids[dst], "write", int(address, 16), 4] += 1
    traced = Counter(
        (int(src), int(dst), operation, int(address, 16), int(size))
        for src, dst, operation, size, address in re.findall(
            r"vfu: committed fabric effect request=\d+ (\d+) -> (\d+): "
            r"op=(read|write), backing_id=[1-9]\d*, offset=\d+, bytes=(\d+), "
            r"map_id=[1-9]\d*, gpu_va=(0x[0-9a-f]+),",
            server,
        )
    )
    if traced != expected:
        raise RuntimeError(f"Peer effects differ: missing={expected - traced}, extra={traced - expected} in {output}")
    # The server also counts effects with no mapping metadata. Those records
    # cannot match the address pattern above and must not go unaccounted for.
    summaries = re.findall(r"fabric effect trace captured=(\d+), dropped=(\d+)\b", server)
    count = sum(traced.values())
    if summaries != [(str(count), "0")]:
        raise RuntimeError(
            f"Expected {count} captured peer effects and no drops, got {summaries} in {output}/server.log"
        )


def check_recovery(output):
    console = (output / "guest.log").read_text(errors="replace")
    # The real driver names its PCI function in every reset message. Require the
    # user-initiated full reset and success between the two independent HIP runs.
    target = re.search(
        r"^guest: recovery request ([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7])$",
        console,
        re.MULTILINE,
    )
    if not target:
        raise RuntimeError(f"Missing recovery target in {output}/guest.log")
    masked = re.search(
        r"\bguest: recovery msix " + re.escape(target[1])
        + r" wptr=(0x[0-9a-fA-F]+)->(0x[0-9a-fA-F]+) irq=(\d+),(\d+),(\d+) pba=(0x[0-9a-fA-F]+)$",
        console,
        re.MULTILINE,
    )
    if not masked:
        raise RuntimeError(f"Missing masked stock-driver interrupt on {target[1]} in {output}")
    first, last, before, held, after, pba = (int(value, 0) for value in masked.groups())
    if first == last or before != held or after <= held:
        raise RuntimeError(f"Expected IRQ suppression then delivery: {masked[0]} in {output}")
    if pba != 1:
        raise RuntimeError(
            f"Expected only MSI-X vector zero pending on {target[1]}, read PBA={pba:#x}"
        )
    # The IB self-test runs multiple rings. A later IRQ can hide a lost
    # interrupt if the timer completed the first ring's fence.
    begin = console.find(f"guest: recovery ib begin {target[1]}\n", 0, masked.start())
    if begin < 0:
        raise RuntimeError(f"Missing IB probe start on {target[1]} in {output}/guest.log")
    fallback = f"amdgpu {target[1]}: Fence fallback timer expired on ring"
    if fallback in console[begin:masked.start()]:
        raise RuntimeError(f"Fence fallback during IB test on {target[1]} in {output}/guest.log")
    driver = "amdgpu " + re.escape(target[1]) + ": "
    hip_result = (
        r"^owner-peer-refetch: first=0x13579bdf hit=0x13579bdf fresh=0x2468ace0 "
        r"expected_old=0x13579bdf expected_new=0x2468ace0 result=PASS$"
    )
    steps = (
        re.escape(masked[0]),
        r"^guest: recovery before$",
        hip_result,
        re.escape(target[0]),
        driver + r"GPU reset begin!\. Source: +5$",
        driver + r"MODE2 reset$",
        driver + r"GPU reset\([1-9]\d*\) succeeded!$",
        r"^guest: recovery status 0$",
        r"^guest: recovery after$",
        hip_result,
        r"^guest: recovery PASS$",
    )
    for step in steps:
        match = re.search(step, console, re.MULTILINE)
        if not match:
            raise RuntimeError(f"Missing recovery step {step!r} in {output}/guest.log")
        console = console[match.end():]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "case",
        choices=(
            "Network",
            "EmulatedPod",
            "GuestPeer",
            "GuestRebind",
            "GuestRebindQualified",
            "GuestRecovery",
            "GuestLimitedVram",
            "GuestNetwork",
            "GuestPod",
        ),
    )
    parser.add_argument("--config-dir", type=Path, required=True)
    parser.add_argument("--guest-launcher", type=Path)
    parser.add_argument("--rocjitsu", type=Path, required=True)
    parser.add_argument("--rank", type=Path)
    parser.add_argument("--guest-inputs", type=Path)
    args = parser.parse_args()
    if args.case in ("Network", "EmulatedPod", "GuestNetwork", "GuestPod"):
        if not args.rank:
            parser.error(f"{args.case} requires --rank from the corpus RCCL build")
        args.rank = args.rank.resolve(strict=True)
    if args.case.startswith("Guest"):
        if not args.guest_launcher:
            parser.error(f"{args.case} requires --guest-launcher")
        guest_launcher = args.guest_launcher.resolve(strict=True)
    launchers = Path(__file__).resolve().with_name("launchers")
    config = args.config_dir.resolve(strict=True)
    log_root = os.environ.get("ROCJITSU_CTS_LOG_DIR")
    if log_root:
        Path(log_root).mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix=f"{args.case}-", dir=log_root)) / "run"
    print(f"Workload logs: {output}", flush=True)
    common = ["--rocjitsu", args.rocjitsu.resolve(strict=True), "--output", output]
    topology = (
        "gfx1250_mi455x_kmd_2node_net.json"
        if args.case in ("Network", "GuestNetwork", "GuestLimitedVram")
        else "gfx1250_mi455x_kmd_4node_2gpu_if.json"
    )
    common += ["--config", config / topology]
    if args.case == "Network":
        command = [
            launchers / "run-rccl-scaleout.py",
            "--rank-binary",
            args.rank,
            "--node",
            "node0",
            "--node",
            "node1",
            "--gtest-filter",
            "RcclTest.*",
            "--seed",
            "79",
        ]
    else:
        if args.case == "EmulatedPod":
            # The pod checks HIP IPC peer channels. RCCL also supports VMM handles on gfx1250.
            os.environ["NCCL_CUMEM_ENABLE"] = "0"
            command = [launchers / "run-rccl-pod-emulated.py", "--rank-binary", args.rank]
        else:
            if not args.guest_inputs:
                parser.error(
                    "select the guest artifact manifest with ROCJITSU_CTS_GUEST_INPUTS"
                )
            manifest = args.guest_inputs.resolve(strict=True)
            inputs = json.loads(manifest.read_text())
            if args.case == "GuestRebindQualified":
                if inputs.get("driver_profile") != "qualified":
                    parser.error("GuestRebindQualified requires the qualified driver manifest")
                args.case = "GuestRebind"
            elif inputs.get("driver_profile", "stock") != "stock":
                parser.error(f"{args.case} requires the stock driver manifest")

            def artifact(name):
                return (manifest.parent / inputs[name]).resolve(strict=True)

            common += ["--qemu", artifact("qemu"), "--kernel", artifact("kernel")]
            if args.case == "GuestLimitedVram":
                command = [
                    guest_launcher,
                    "--node",
                    "node0",
                    "--initramfs",
                    artifact("peer_initramfs"),
                    "--socket",
                    output / "gpu0.sock",
                    "--accel",
                    "tcg",
                    "--smp",
                    "2",
                    "--memory",
                    "4G",
                    "--append",
                    "console=ttyS0 rdinit=/init panic=-1 amdgpu.discovery=1 "
                    "amdgpu.emu_mode=1 amdgpu.fw_load_type=0 amdgpu.vm_update_mode=3 "
                    "amdgpu.gpu_recovery=0 amdgpu.vramlimit=256 amdgpu.ip_block_mask=0x3f "
                    "rocjitsu.limited_vram=1",
                    "--expect-log",
                    "limited-vram: bar0_bytes=268435456 vram_bytes=268435456",
                    "--expect-log",
                    "limited-vram: oversized allocation rejected",
                    "--expect-log",
                    "pod: node=0 copy_gpus=1 rounds=4 result=PASS",
                    "--expect-log",
                    "guest: limited-vram PASS",
                    "--reject-log",
                    "Kernel panic",
                ]
            elif args.case in ("GuestPeer", "GuestRebind", "GuestRecovery"):
                recovery = args.case == "GuestRecovery"
                driver_args = (
                    "amdgpu.gpu_recovery=1 amdgpu.dpm=1 amdgpu.ip_block_mask=0x7f rocjitsu.recovery=1"
                    if recovery
                    else "amdgpu.gpu_recovery=0 amdgpu.ip_block_mask=0x3f"
                )
                vm_mode = 0 if args.case == "GuestPeer" else 3
                if args.case == "GuestRebind":
                    driver_args += " rocjitsu.rebind=1"
                command = [
                    guest_launcher,
                    "--node",
                    "node0",
                    "--initramfs",
                    artifact("peer_initramfs"),
                    "--socket",
                    output / "gpu0.sock",
                    "--socket",
                    output / "gpu1.sock",
                    "--accel",
                    "tcg",
                    "--smp",
                    "2",
                    "--memory",
                    "12G",
                    "--p2v-switch-topology",
                    "--p2v-atomic-root",
                    "--fabric-effect-trace",
                    "--append",
                    "console=ttyS0 rdinit=/init panic=-1 amdgpu.discovery=1 amdgpu.emu_mode=1 "
                    f"amdgpu.fw_load_type=0 amdgpu.vm_update_mode={vm_mode} amdgpu.vramlimit=1024 "
                    + driver_args,
                    "--expect-log",
                    {
                        "GuestPeer": "guest: owner-peer-refetch PASS",
                        "GuestRebind": "guest: rebind workloads complete",
                        "GuestRecovery": "guest: recovery PASS",
                    }[args.case],
                    "--expect-log",
                    "fresh=0x2468ace0 expected_old=0x13579bdf expected_new=0x2468ace0 result=PASS",
                    "--reject-log",
                    "guest: owner-peer-refetch FAIL",
                    "--reject-log",
                    "Kernel panic",
                ]
                if recovery:
                    command.extend(["--expect-log", "guest: checked pending bit on masked vector zero"])
                if args.case == "GuestRebind":
                    for warning in ("WARNING:", "Oops:", "is non-zero when fini"):
                        command.extend(["--reject-log", warning])
            else:
                provenance = [
                    key for key in ("driver_source", "driver_package") if key in inputs
                ]
                if len(provenance) != 1:
                    parser.error(
                        "supply one guest driver source archive or driver package"
                    )
                driver_input = provenance[0]
                rank_hash = inputs.get("pod_rank_sha256")
                if not isinstance(rank_hash, str):
                    parser.error(
                        "regenerate the guest images to include pod_rank_sha256 in inputs.json"
                    )
                command = [
                    launchers / "rccl_pod_vfio.py",
                    "--guest-launcher",
                    guest_launcher,
                    "--initramfs",
                    artifact("pod_initramfs"),
                    "--driver-module",
                    artifact("driver_module"),
                    "--" + driver_input.replace("_", "-"),
                    artifact(driver_input),
                    "--guest-rank-sha256",
                    rank_hash,
                    "--rank-binary",
                    args.rank,
                ]
                if args.case == "GuestNetwork":
                    command.append("--network-only")
                # Deliver cancellation directly to the controller that owns the guests.
                os.execv(sys.executable, [sys.executable, *command, *common])
    invocation = [sys.executable, *command, *common]
    if args.case == "GuestRebind":
        # A driver stuck inside bind can also block guest poweroff. Let the
        # launcher's SIGTERM handler reap QEMU and its VFIO server on timeout.
        invocation = ["timeout", "--kill-after=20s", "300s", *invocation]
    subprocess.run(invocation, check=True)
    if args.case in ("GuestPeer", "GuestRebind", "GuestRecovery"):
        if args.case == "GuestRecovery":
            check_recovery(output)
        elif args.case == "GuestPeer":
            guest = (output / "guest.log").read_text(errors="replace")
            copies = re.findall(r"^guest: SDMA page-table copies observed=(\d+)$", guest, re.M)
            if len(copies) != 1 or int(copies[0]) == 0:
                raise RuntimeError(f"Missing a positive SDMA page-table copy count in {output}/guest.log")
        log = (output / "server.log").read_text()
        check_peer_effects(output, log, config / topology, runs=1 if args.case == "GuestPeer" else 2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
