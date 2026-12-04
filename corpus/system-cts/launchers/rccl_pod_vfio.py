#!/usr/bin/env python3

# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

"""Run and verify an RCCL pod of VFIO guests over a host-local NIC segment."""

from __future__ import annotations

import argparse
from collections import Counter
from collections.abc import Iterator
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import subprocess
import sys
import time

CASES = ("AllReduce", "Broadcast", "AllGather", "ReduceScatter", "SendRecv")
SIZES = (64, 262144)
ITERATIONS = 3
RANK_HEADER = re.compile(r"^pod: === rank=(\d+) size=(\d+) log ===$", re.M)
PAYLOAD = re.compile(r"RCCL payload case=(\w+) rank=(\d+) iter=(\d+) elements=(\d+)")
INIT_COMPLETE = re.compile(
    r"NCCL INFO \S+ comm (0x[0-9a-f]+) rank (\d+) nranks (\d+) "
    r"cudaDev \d+ nvmlDev (\d+) busId ([0-9a-f]+) commId (0x[0-9a-f]+) - Init COMPLETE$",
    re.M,
)
CHANNEL = re.compile(
    r"NCCL INFO Channel \d+/\d+\s*: (\d+)\[([0-9a-f]+)\] -> "
    r"(\d+)\[([0-9a-f]+)\](?: \[(send|receive)\])? "
    r"via (\S+) comm (0x[0-9a-f]+) nRanks (\d+)$"
)
ROUTE = re.compile(
    r"committed fabric effects (\d+) -> (\d+): reads=(\d+), "
    r"writes=(\d+), read_bytes=(\d+), write_bytes=(\d+)"
)
EFFECT = re.compile(
    r"committed fabric effect request=(\d+) (\d+) -> (\d+): "
    r"op=(read|write), backing_id=(\d+), offset=(\d+), bytes=(\d+)"
)
TRACE = re.compile(r"fabric effect trace captured=(\d+), dropped=(\d+)")


class GateError(RuntimeError):
    pass


@dataclass(frozen=True)
class PodProfile:
    nodes: int
    gpus_per_node: int
    sizes: tuple[int, ...]
    vcpus: int
    memory: str


MIXED_POD = PodProfile(4, 2, SIZES, vcpus=4, memory="12G")
NETWORK_PAIR = PodProfile(2, 1, (1026,), vcpus=2, memory="4G")


@dataclass
class GuestLog:
    sections: dict[tuple[int, int], str]
    bus_ids: tuple[int, ...]
    rank_sha256: str


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def verify_guarded_copies(guest: str, node: int, bdfs: list[str]) -> None:
    copies = list(re.finditer(r"^pod: node=\d+ copy_gpus=.*$", guest, re.M))
    if (
        len(copies) != 1
        or copies[0][0] != f"pod: node={node} copy_gpus=2 rounds=4 result=PASS"
    ):
        raise GateError(f"node {node}: missing complete two-GPU round trips")

    samples = {"before": {}, "after": {}}
    for record in re.finditer(
        rf"^pod: node={node} irq_phase=(before|after) "
        r"bdf=(\S+) msix=(\d+) counts=(\d+(?:,\d+)*)$",
        guest,
        re.M,
    ):
        phase, bdf, irq, counts = record.groups()
        if (phase == "before") != (record.start() < copies[0].start()):
            raise GateError(f"node {node}: out-of-order {phase} IRQ sample for {bdf}")
        if bdf in samples[phase]:
            raise GateError(f"node {node}: duplicate {phase} IRQ sample for {bdf}")
        samples[phase][bdf] = (int(irq), sum(map(int, counts.split(","))))
    before, after = samples["before"], samples["after"]
    vectors = {irq for irq, _ in before.values()}
    if before.keys() != set(bdfs) or after.keys() != set(bdfs) or len(vectors) != 2:
        raise GateError(
            f"node {node}: expected distinct MSI-X vectors for {bdfs}, saw {samples}"
        )
    for bdf, (irq, initial) in before.items():
        final_irq, final = after[bdf]
        if final_irq != irq or final <= initial:
            raise GateError(
                f"node {node}: MSI-X delivery did not advance on {bdf} IRQ {irq}: {samples}"
            )


def guest_sections(
    path: Path,
    node: int,
    driver_hash: str | None = None,
    profile: PodProfile = MIXED_POD,
    rank_hash: str | None = None,
) -> GuestLog:
    raw = path.read_text(encoding="utf-8", errors="replace")
    clean = re.sub(r"\x1b\[[0-9;]*m", "", raw).replace("\r", "")
    peer = 2 if node == 0 else 1
    node_records = re.findall(
        r"^pod: node=\d+ (?:gpu_count|rank_sha256|nic_ip|result)=.*$", clean, re.M
    )
    digest = re.escape(driver_hash) if driver_hash is not None else r"[0-9a-f]{64}"
    device = (
        rf"pod: node={node} gpu_count={profile.gpus_per_node} driver_sha256={digest}"
    )
    if not node_records or not re.fullmatch(device, node_records[0]):
        raise GateError(f"node {node}: missing or incorrect GPU count or driver hash")
    executable = re.fullmatch(
        rf"pod: node={node} rank_sha256=([0-9a-f]{{64}})",
        node_records[1] if len(node_records) > 1 else "",
    )
    if executable is None:
        raise GateError(f"node {node}: missing guest rank SHA-256")
    if rank_hash is not None and executable[1] != rank_hash:
        raise GateError(
            f"node {node}: guest rank SHA-256 {executable[1]} != {rank_hash}"
        )
    if node_records[2:] != [
        f"pod: node={node} nic_ip=10.77.0.{node + 1} peer=10.77.0.{peer} PASS",
        f"pod: node={node} result=PASS",
    ]:
        raise GateError(f"node {node}: missing or incorrect NIC or completion record")
    if "pod: FATAL:" in clean or "RCCL_COLLECTIVE_TIMEOUT" in clean:
        raise GateError(f"node {node}: guest reported a failure or deadline")
    devices = re.findall(
        rf"^pod: node={node} gpu=(\d+) bdf=([0-9a-f]{{4}}:[0-9a-f]{{2}}:[01][0-9a-f]\.[0-7])$",
        clean,
        re.M,
    )
    bdfs = [bdf for _, bdf in devices]
    if [int(index) for index, _ in devices] != list(range(profile.gpus_per_node)) or (
        bdfs != sorted(set(bdfs))
    ):
        raise GateError(f"node {node}: invalid bound GPU list {devices}")
    # RCCL prints the PCI address as hex without separators or leading zeros.
    bus_ids = tuple(int(bdf.replace(":", "").replace(".", ""), 16) for bdf in bdfs)
    if profile == MIXED_POD:
        verify_guarded_copies(clean, node, bdfs)
    headers = list(RANK_HEADER.finditer(clean))
    sections = {}
    for index, header in enumerate(headers):
        rank, size = map(int, header.groups())
        end = headers[index + 1].start() if index + 1 < len(headers) else len(clean)
        key = (rank, size)
        if key in sections:
            raise GateError(f"node {node}: duplicate rank section {key}")
        sections[key] = clean[header.end() : end]
    first_rank = node * profile.gpus_per_node
    expected = {
        (first_rank + local, size)
        for local in range(profile.gpus_per_node)
        for size in profile.sizes
    }
    if set(sections) != expected:
        raise GateError(f"node {node}: rank sections {set(sections)} != {expected}")
    for (rank, size), section in sections.items():
        begins = re.findall(
            r"^pod: rank=(\d+) gpu=(\d+) size=(\d+) begin$", section, re.M
        )
        if begins != [(str(rank), str(rank - first_rank), str(size))]:
            raise GateError(
                f"node {node}: incorrect local GPU for rank {rank} size {size}"
            )
    exits = re.findall(r"^pod: rank=(\d+) size=(\d+) exit=(\S+)$", clean, re.M)
    if Counter(
        (int(rank), int(size), status) for rank, size, status in exits
    ) != Counter((rank, size, "0") for rank, size in expected):
        raise GateError(f"node {node}: missing, duplicate or unsuccessful rank exit")
    return GuestLog(sections, bus_ids, executable[1])


def verify_channels(
    case_log: str,
    case: str,
    rank: int,
    profile: PodProfile,
    bus_ids: tuple[int, ...],
    comm: str,
    nvml_dev: str,
) -> tuple[set[tuple[int, int]], set[tuple[int, int]]]:
    local = set()
    network = set()
    world_size = profile.nodes * profile.gpus_per_node
    for line in case_log.splitlines():
        if "NCCL INFO Channel " not in line or "->" not in line:
            continue
        match = CHANNEL.search(line)
        if not match:
            raise GateError(f"{case} rank {rank}: malformed channel: {line}")
        (
            source_text,
            src_dev,
            target_text,
            dst_dev,
            direction,
            transport,
            handle,
            count,
        ) = match.groups()
        if handle != comm or int(count) != world_size:
            raise GateError(f"{case} rank {rank}: wrong channel communicator: {line}")
        source, target = int(source_text), int(target_text)
        # RCCL logs IPC during send setup; NET receive setup names the peer first.
        reporter = target if direction == "receive" else source
        if (
            source >= world_size
            or target >= world_size
            or source == target
            or reporter != rank
        ):
            raise GateError(
                f"{case} rank {rank}: invalid {direction or 'IPC'} channel {source}->{target}"
            )
        same_node = source // profile.gpus_per_node == target // profile.gpus_per_node
        if (
            same_node
            and not direction
            and transport in ("P2P/IPC", "P2P/IPC/read", "P2P/IPC/CE")
        ):
            if (
                int(src_dev, 16) != bus_ids[source % profile.gpus_per_node]
                or int(dst_dev, 16) != bus_ids[target % profile.gpus_per_node]
            ):
                raise GateError(f"{case} rank {rank}: wrong P2P busId: {line}")
            local.add((source, target))
        elif not same_node and direction and transport.startswith("NET/Socket/"):
            # NET reports nvmlDev indices; IPC reports PCI bus IDs.
            if (dst_dev if direction == "receive" else src_dev) != nvml_dev:
                raise GateError(f"{case} rank {rank}: wrong NET device: {line}")
            network.add((source, target))
        else:
            raise GateError(
                f"{case} rank {rank}: wrong transport {transport} for {source}->{target}"
            )
    if profile.gpus_per_node > 1 and not local:
        raise GateError(f"{case} rank {rank}: no local P2P/IPC channel")
    if not network:
        raise GateError(f"{case} rank {rank}: no cross-node NET/Socket channel")
    if profile == NETWORK_PAIR and case == "SendRecv" and len(network) != 2:
        raise GateError(
            f"{case} rank {rank}: expected both directed NET/Socket channels"
        )
    return local, network


def verify_rank(
    section: str,
    rank: int,
    size: int,
    node: int,
    bus_ids: tuple[int, ...],
    profile: PodProfile = MIXED_POD,
) -> dict:
    runs = list(re.finditer(r"^\[\s*RUN\s*\]\s+RcclTest\.(\w+)\s*$", section, re.M))
    passed = list(re.finditer(r"^\[\s*OK\s*\]\s+RcclTest\.(\w+)", section, re.M))
    if any(
        tuple(marker[1] for marker in markers) != CASES for markers in (runs, passed)
    ):
        raise GateError(f"rank {rank} size {size}: missing numerical case success")
    if not re.search(r"^\[\s*PASSED\s*\]\s+5 tests?\.", section, re.M):
        raise GateError(f"rank {rank} size {size}: missing passing summary")
    if re.search(r"^\[\s*FAILED\s*\]", section, re.M):
        raise GateError(f"rank {rank} size {size}: GoogleTest failure")
    if re.search(r"\b(?:h2d|copy|sentinel|result)?_?mismatches=[1-9]", section):
        raise GateError(f"rank {rank} size {size}: numerical mismatch")

    local_channels = set()
    network_channels = set()
    comm_ids = {}
    for start, end in zip(runs, passed):
        case = start[1]
        case_log = section[start.end() : end.start()]
        expected = [(case, str(rank), str(i), str(size)) for i in range(ITERATIONS)]
        if PAYLOAD.findall(case_log) != expected:
            raise GateError(
                f"{case} rank {rank} size {size}: incorrect case/iteration/size record"
            )
        inits = INIT_COMPLETE.findall(case_log)
        if len(inits) != 1:
            raise GateError(f"{case} rank {rank}: expected one RCCL Init COMPLETE")
        comm, init_rank, count, nvml_dev, bus_id, comm_id = inits[0]
        if (
            int(init_rank) != rank
            or int(count) != profile.nodes * profile.gpus_per_node
        ):
            raise GateError(f"{case} rank {rank}: incorrect RCCL rank or world size")
        expected_bus_id = bus_ids[rank % profile.gpus_per_node]
        if int(bus_id, 16) != expected_bus_id:
            raise GateError(
                f"{case} rank {rank}: RCCL busId {bus_id} != {expected_bus_id:x}"
            )
        comm_ids[case] = comm_id
        local, network = verify_channels(
            case_log, case, rank, profile, bus_ids, comm, nvml_dev
        )
        local_channels.update(local)
        network_channels.update(network)
    return {
        "rank": rank,
        "node": node,
        "bus_id": bus_id,
        "comm_ids": comm_ids,
        "size_elements": size,
        "iterations_per_case": ITERATIONS,
        "cases_passed": list(CASES),
        "numerical_mismatches": 0,
        "local_p2p_channels": sorted(local_channels),
        "cross_node_net_channels": sorted(network_channels),
    }


def verify_communicators(rank_results: list[dict]) -> None:
    # comm is process-local and may be reused. Only commId is shared across ranks.
    seen = {}
    for result in rank_results:
        for case, comm_id in result["comm_ids"].items():
            size = result["size_elements"]
            if seen.setdefault((case, size), comm_id) != comm_id:
                raise GateError(
                    f"{case} size {size}: different commId on rank {result['rank']}"
                )


def fabric_messages(path: Path, prefix: str) -> Iterator[str]:
    marker = f"{prefix}: "
    with path.open(encoding="utf-8", errors="replace") as stream:
        for line in stream:
            _, separator, message = line.partition(marker)
            if separator:
                yield message


def verify_fabric(
    path: Path, node: int, prefix: str = "vfu", gpu_ids: tuple[int, ...] | None = None
) -> dict:
    route_totals: dict[str, dict[str, int]] = {}
    traced: dict[str, dict[str, int]] = {}
    captured = []
    request_ids = set()
    for line in fabric_messages(path, prefix):
        if match := ROUTE.search(line):
            source, target, reads, writes, read_bytes, write_bytes = map(
                int, match.groups()
            )
            route = f"{source}->{target}"
            if route in route_totals:
                raise GateError(f"node {node}: duplicate route total {route}")
            route_totals[route] = dict(
                reads=reads,
                writes=writes,
                read_bytes=read_bytes,
                write_bytes=write_bytes,
            )
        if match := EFFECT.search(line):
            request, source, target, op, backing, _offset, length = match.groups()
            request = int(request)
            if (
                request in request_ids
                or (prefix == "vfu" and int(backing) == 0)
                or int(length) <= 0
            ):
                raise GateError(f"node {node}: invalid committed effect {request}")
            request_ids.add(request)
            route = f"{source}->{target}"
            totals = traced.setdefault(
                route, dict(reads=0, writes=0, read_bytes=0, write_bytes=0)
            )
            totals["writes" if op == "write" else "reads"] += 1
            totals["write_bytes" if op == "write" else "read_bytes"] += int(length)
        if match := TRACE.search(line):
            captured.append(tuple(map(int, match.groups())))
    if gpu_ids is None:  # The emulated controller uses the fixed four-node fixture.
        gpu_ids = (1250 + 2 * node, 1251 + 2 * node)
    expected = {
        f"{source}->{target}"
        for source in gpu_ids
        for target in gpu_ids
        if source != target
    }
    if set(route_totals) != expected or set(traced) != expected:
        raise GateError(f"node {node}: incorrect directed GPU routes")
    if any(route_totals[route] != traced[route] for route in expected):
        raise GateError(f"node {node}: directed effect trace disagrees with totals")
    if any(sum(route_totals[route].values()) == 0 for route in expected):
        raise GateError(f"node {node}: expected directed route has no committed bytes")
    if not expected:
        # The VFIO server only has a peer fabric when multiple GPUs share it.
        if captured:
            raise GateError(f"node {node}: unexpected single-GPU fabric trace")
        return {"routes": {}, "trace_enabled": False}
    if captured != [(len(request_ids), 0)]:
        raise GateError(f"node {node}: effect trace missing or dropped")
    return {
        "routes": route_totals,
        "trace_captured": len(request_ids),
        "trace_dropped": 0,
    }


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in (
        "qemu",
        "kernel",
        "initramfs",
        "rocjitsu",
        "config",
        "driver-module",
        "rank-binary",
        "guest-launcher",
        "output",
    ):
        parser.add_argument("--" + name, type=Path, required=True)
    provenance = parser.add_mutually_exclusive_group(required=True)
    provenance.add_argument("--driver-package", type=Path)
    provenance.add_argument(
        "--driver-source",
        type=Path,
        help="Source archive used to build the guest driver",
    )
    parser.add_argument("--timeout", type=int, default=5400)
    parser.add_argument("--mcast-group", default="239.192.14.1")
    parser.add_argument(
        "--guest-rank-sha256",
        help="expected SHA-256 of the staged executable from the guest manifest",
    )
    parser.add_argument(
        "--network-only",
        action="store_true",
        help="run the two-node, single-GPU NET/Socket control",
    )
    return parser.parse_args()


def run(args: argparse.Namespace) -> dict:
    if args.guest_rank_sha256 is not None and not re.fullmatch(
        r"[0-9a-f]{64}", args.guest_rank_sha256
    ):
        raise GateError("invalid guest rank SHA-256")
    inputs = {
        key: getattr(args, key).resolve(strict=True)
        for key in (
            "qemu",
            "kernel",
            "initramfs",
            "rocjitsu",
            "config",
            "driver_module",
            "driver_source" if args.driver_source else "driver_package",
            "rank_binary",
            "guest_launcher",
        )
    }
    output = args.output.resolve()
    if output.exists():
        raise GateError(f"output already exists: {output}")
    manifest = json.loads(inputs["config"].read_text())
    driver_hash = sha256(inputs["driver_module"])
    nodes = manifest["system"]["nodes"]
    profile = NETWORK_PAIR if args.network_only else MIXED_POD
    if len(nodes) != profile.nodes or any(
        len(node["gpus"]) != profile.gpus_per_node for node in nodes
    ):
        raise GateError(
            f"manifest must have {profile.nodes} nodes with {profile.gpus_per_node} GPU(s) each"
        )
    for index, node in enumerate(nodes):
        if node["id"] != f"node{index}":
            raise GateError(f"expected manifest node ID node{index}")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    segment = f"{args.mcast_group}:{port}"
    run_id = secrets.token_hex(16)
    output.mkdir(parents=True, mode=0o700)
    records = []
    processes = []
    start = time.monotonic()
    failure = None
    interrupted = None

    def stop(signum, _frame):
        # Keep Popen, registration and reaping uninterrupted, even on a second signal.
        nonlocal interrupted
        interrupted = signal.Signals(signum)

    handlers = {
        sig: signal.signal(sig, stop) for sig in (signal.SIGTERM, signal.SIGINT)
    }
    try:
        for node in range(profile.nodes):
            if interrupted:
                break
            node_output = output / f"node{node}"
            kernel_args = (
                "console=ttyS0 rdinit=/init panic=-1 amdgpu.discovery=1 "
                "amdgpu.emu_mode=1 amdgpu.fw_load_type=0 amdgpu.vm_update_mode=3 "
                "amdgpu.gpu_recovery=0 amdgpu.vramlimit=1024 amdgpu.ip_block_mask=0x3f "
                f"rocjitsu.pod.node={node} rocjitsu.pod.run_id={run_id} "
                f"rocjitsu.pod.nodes={profile.nodes} rocjitsu.pod.gpus={profile.gpus_per_node} "
                f"rocjitsu.pod.sizes={','.join(str(size) for size in profile.sizes)}"
            )
            command = [
                sys.executable,
                str(inputs["guest_launcher"]),
                "--qemu",
                str(inputs["qemu"]),
                "--kernel",
                str(inputs["kernel"]),
                "--initramfs",
                str(inputs["initramfs"]),
                "--rocjitsu",
                str(inputs["rocjitsu"]),
                "--config",
                str(inputs["config"]),
                "--node",
                f"node{node}",
                "--output",
                str(node_output),
                "--socket",
                str(node_output / "gpu0.sock"),
                "--net-socket-mcast",
                segment,
                "--net-mac",
                f"02:00:00:00:14:{node + 1:02x}",
                "--accel",
                "tcg",
                "--smp",
                str(profile.vcpus),
                "--memory",
                profile.memory,
                "--append",
                kernel_args,
                "--expect-log",
                f"pod: node={node} result=PASS",
                "--reject-log",
                "pod: FATAL:",
                "--reject-log",
                "[  FAILED  ]",
            ]
            if profile.gpus_per_node == 2:
                command.extend(
                    [
                        "--socket",
                        str(node_output / "gpu1.sock"),
                        "--p2v-switch-topology",
                        "--p2v-atomic-root",
                        "--fabric-effect-trace",
                    ]
                )
            launcher_log = output / f"node{node}-launcher.log"
            environment = os.environ.copy()
            environment["ROCJITSU_RUNTIME_DIR"] = str(output / f"runtime-node{node}")
            environment["XDG_RUNTIME_DIR"] = str(output / f"xdg-node{node}")
            (output / f"runtime-node{node}").mkdir(mode=0o700)
            (output / f"xdg-node{node}").mkdir(mode=0o700)
            for key in tuple(environment):
                if key.startswith("GTEST_") or key in (
                    "HIP_VISIBLE_DEVICES",
                    "ROCR_VISIBLE_DEVICES",
                    "CUDA_VISIBLE_DEVICES",
                ):
                    environment.pop(key)
            with launcher_log.open("wb") as log:
                process = subprocess.Popen(
                    command,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    env=environment,
                    start_new_session=True,
                )
                processes.append(process)
            records.append(
                {
                    "node": node,
                    "command": command,
                    "launcher_log": str(launcher_log),
                    "environment": {
                        key: environment[key]
                        for key in (
                            "ROCJITSU_RUNTIME_DIR",
                            "XDG_RUNTIME_DIR",
                        )
                    },
                }
            )
        deadline = time.monotonic() + args.timeout
        while not interrupted:
            statuses = [process.poll() for process in processes]
            if any(status is not None and status != 0 for status in statuses):
                raise GateError(f"node launcher failed: {statuses}")
            if all(status == 0 for status in statuses):
                break
            if time.monotonic() >= deadline:
                raise GateError(f"{profile.nodes}-guest deadline exceeded: {statuses}")
            for node in range(profile.nodes):
                for log_name in ("guest.log", "server.log"):
                    path = output / f"node{node}" / log_name
                    if path.exists() and path.stat().st_size > 1 << 30:
                        raise GateError(f"log cap exceeded: {path}")
            time.sleep(0.5)
    except Exception as error:
        failure = str(error)
    finally:
        try:
            for process in processes:
                if process.poll() is None:
                    process.send_signal(signal.SIGTERM)
            for process in processes:
                try:
                    process.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=10)
                    failure = (
                        failure or "launcher cleanup failed"
                    ) + "; forced SIGKILL"
        finally:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)
    if interrupted:
        failure = failure or f"pod cancelled by {interrupted.name}"
    statuses = [process.returncode for process in processes]
    rank_results = []
    fabric_results = []
    guest_rank_sha256 = None
    if failure is None:
        try:
            for node in range(profile.nodes):
                node_output = output / f"node{node}"
                guest = guest_sections(
                    node_output / "guest.log",
                    node,
                    driver_hash,
                    profile,
                    guest_rank_sha256 or args.guest_rank_sha256,
                )
                guest_rank_sha256 = guest.rank_sha256
                for (rank, size), section in sorted(guest.sections.items()):
                    rank_results.append(
                        verify_rank(section, rank, size, node, guest.bus_ids, profile)
                    )
                gpu_ids = tuple(gpu["gpu_id"] for gpu in nodes[node]["gpus"])
                fabric_results.append(
                    verify_fabric(node_output / "server.log", node, gpu_ids=gpu_ids)
                )
            verify_communicators(rank_results)
        except (GateError, OSError) as error:
            failure = str(error)
    leftover = [str(path) for path in output.glob("node*/gpu*.sock")]
    if leftover:
        failure = (
            failure + "; " if failure else ""
        ) + f"VFIO sockets remain: {leftover}"
    artifact_paths = [inputs[key] for key in inputs]
    artifact_paths += [
        output / f"node{node}" / name
        for node in range(profile.nodes)
        for name in ("guest.log", "server.log", "run-manifest.json")
    ]
    artifact_paths += [
        output / f"node{node}-launcher.log" for node in range(profile.nodes)
    ]
    hashes = {str(path): sha256(path) for path in artifact_paths if path.is_file()}
    result = {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "elapsed_seconds": round(time.monotonic() - start, 2),
        "status": "PASS" if failure is None else "FAIL",
        "failure": failure,
        "mode": "qemu_vfio",
        "run_id": run_id,
        "nic_segment": segment,
        "node_commands": records,
        "node_statuses": statuses,
        "rank_results": rank_results,
        "fabric_results": fabric_results,
        "remaining_vfio_sockets": leftover,
        "host_rank_sha256": hashes[str(inputs["rank_binary"])],
        "guest_rank_sha256": guest_rank_sha256,
        "sha256": hashes,
    }
    (output / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return result


def main() -> int:
    args = parse_args()
    try:
        result = run(args)
    except (GateError, OSError, ValueError) as error:
        print(f"pod gate setup failed: {error}", file=sys.stderr)
        return 1
    print(
        f"same-host VFIO pod gate: {result['status']}; record={args.output / 'result.json'}"
    )
    if result["failure"]:
        print(result["failure"], file=sys.stderr)
    return 0 if result["status"] == "PASS" else 1


if __name__ == "__main__":
    raise SystemExit(main())
