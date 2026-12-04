# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

import argparse
import json
from pathlib import Path
import signal
import subprocess
import tempfile
import unittest
from unittest import mock

import rccl_pod_vfio as pod


class PodEvidenceTest(unittest.TestCase):
    def test_guest_requires_its_nic_local_gpu_and_successful_rank_exit(self):
        size = pod.NETWORK_PAIR.sizes[0]
        driver_hash = "1" * 64
        rank_hash = "a" * 64
        records = [
            "pod: node=1 gpu=0 bdf=0000:00:04.0\n"
            f"pod: node=1 gpu_count=1 driver_sha256={driver_hash}\n"
            f"pod: node=1 rank_sha256={rank_hash}",
            "pod: node=1 nic_ip=10.77.0.2 peer=10.77.0.1 PASS",
            f"pod: rank=1 size={size} exit=0",
            f"pod: === rank=1 size={size} log ===",
            f"pod: rank=1 gpu=0 size={size} begin",
            "pod: node=1 result=PASS",
        ]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "guest.log"
            path.write_text("\n".join(records))
            guest = pod.guest_sections(
                path, 1, driver_hash, pod.NETWORK_PAIR, rank_hash
            )
            self.assertEqual(set(guest.sections), {(1, size)})
            self.assertEqual(guest.rank_sha256, rank_hash)
            self.assertEqual(guest.bus_ids, (0x40,))
            for index, replacement in (
                (0, records[0].replace("gpu_count=1", "gpu_count=2")),
                (0, records[0].replace("gpu=0", "gpu=1")),
                (0, records[0].replace(driver_hash, rank_hash)),
                (0, records[0].replace(rank_hash, driver_hash)),
                (0, records[0].replace("rank_sha256", "missing")),
                (0, records[0] + "0"),
                (1, "pod: node=1 nic_ip=10.77.0.2 peer=10.77.0.2 PASS"),
                (2, ""),
                (2, f"pod: rank=1 size={size} exit=failed"),
                (2, records[2] + "\n" + records[2]),
                (3, f"pod: === rank=0 size={size} log ==="),
                (4, f"pod: rank=1 gpu=1 size={size} begin"),
            ):
                with self.subTest(replacement=replacement):
                    invalid = records.copy()
                    invalid[index] = replacement
                    path.write_text("\n".join(invalid))
                    with self.assertRaises(pod.GateError):
                        pod.guest_sections(
                            path, 1, driver_hash, pod.NETWORK_PAIR, rank_hash
                        )

    def test_pod_requires_complete_guarded_copies(self):
        copy = "pod: node=0 copy_gpus=2 rounds=4 result=PASS"
        first_after = "pod: node=0 irq_phase=after bdf=0000:03:00.0 msix=28 counts=1,7"
        records = [
            "pod: node=0 gpu=0 bdf=0000:03:00.0",
            "pod: node=0 gpu=1 bdf=0000:04:00.0",
            "pod: node=0 gpu_count=2 driver_sha256=" + "a" * 64,
            "pod: node=0 rank_sha256=" + "b" * 64,
            "pod: node=0 nic_ip=10.77.0.1 peer=10.77.0.2 PASS",
            "pod: node=0 irq_phase=before bdf=0000:03:00.0 msix=28 counts=0,7",
            "pod: node=0 irq_phase=before bdf=0000:04:00.0 msix=29 counts=2,0",
            copy,
            first_after,
            "pod: node=0 irq_phase=after bdf=0000:04:00.0 msix=29 counts=3,0",
        ]
        for size in pod.SIZES:
            for rank in range(2):
                records.extend(
                    [
                        f"pod: rank={rank} size={size} exit=0",
                        f"pod: === rank={rank} size={size} log ===",
                        f"pod: rank={rank} gpu={rank} size={size} begin",
                    ]
                )
        records.append("pod: node=0 result=PASS")
        log = "\n".join(records)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "guest.log"
            path.write_text(log)
            self.assertEqual(pod.guest_sections(path, 0).bus_ids, (0x3000, 0x4000))
            for invalid in (
                "",
                copy + "\n" + copy,
                copy.replace("node=0", "node=1"),
                copy.replace("rounds=4", "rounds=3"),
                copy.replace("PASS", "FAIL"),
            ):
                with self.subTest(invalid=invalid):
                    path.write_text(log.replace(copy, invalid))
                    with self.assertRaisesRegex(pod.GateError, "round trips"):
                        pod.guest_sections(path, 0)
            for old, new in (
                ("counts=3,0", "counts=2,0"),
                ("bdf=0000:04:00.0 msix", "bdf=0000:05:00.0 msix"),
                ("msix=29", "msix=28"),
                ("msix=28 counts=1", "msix=30 counts=1"),
                (first_after, ""),
            ):
                with self.subTest(replacement=new):
                    path.write_text(log.replace(old, new))
                    with self.assertRaisesRegex(pod.GateError, "IRQ|MSI-X"):
                        pod.guest_sections(path, 0)
            stale = first_after.replace("counts=1,7", "counts=0,7")
            for error, lines in (
                ("out-of-order after IRQ", [first_after, copy]),
                ("duplicate after IRQ", [copy, stale, first_after]),
            ):
                with self.subTest(error=error):
                    path.write_text(
                        log.replace(f"{copy}\n{first_after}", "\n".join(lines))
                    )
                    with self.assertRaisesRegex(pod.GateError, error):
                        pod.guest_sections(path, 0)

    def test_channel_belongs_to_reported_rank_and_transport(self):
        rank = 1

        send = "1[0] -> 0[0] [send] via NET/Socket/0"
        receive = "0[0] -> 1[0] [receive] via NET/Socket/0"
        local = "1[4000] -> 0[3000] via P2P/IPC"
        remote = "1[1] -> 2[0] [send] via NET/Socket/0"

        def verify(profile, channels, omit_case="", replacement=None):
            size = profile.sizes[0]
            count = profile.nodes * profile.gpus_per_node
            gpu = rank % profile.gpus_per_node
            bus_ids = (0x40,) if profile == pod.NETWORK_PAIR else (0x3000, 0x4000)
            records = []
            for index, case in enumerate(pod.CASES):
                comm = hex(16 + index)
                records.append(f"[ RUN ] RcclTest.{case}")
                if case != omit_case:
                    records.extend(
                        f"NCCL INFO Channel 00/0 : {line} comm {comm} nRanks {count:02}"
                        for line in channels
                    )
                records.append(
                    f"NCCL INFO ncclCommInitRank_impl comm {comm} rank {rank} nranks {count} "
                    f"cudaDev 0 nvmlDev {gpu} busId {bus_ids[gpu]:x} commId {hex(32 + index)} - Init COMPLETE"
                )
                for iteration in range(pod.ITERATIONS):
                    records.append(
                        f"RCCL payload case={case} rank={rank} iter={iteration} elements={size}"
                    )
                records.append(f"[ OK ] RcclTest.{case}")
            records.append("[ PASSED ] 5 tests.")
            section = "\n".join(records)
            if replacement:
                section = section.replace(*replacement, 1)
            return pod.verify_rank(
                section, rank, size, rank // profile.gpus_per_node, bus_ids, profile
            )

        self.assertEqual(
            verify(pod.NETWORK_PAIR, [send, receive])["cross_node_net_channels"],
            [(0, 1), (1, 0)],
        )
        for suffix in ("", "/read", "/CE"):
            with self.subTest(suffix=suffix):
                self.assertEqual(
                    verify(pod.MIXED_POD, [local + suffix, remote])[
                        "local_p2p_channels"
                    ],
                    [(1, 0)],
                )
        with self.assertRaisesRegex(pod.GateError, "Broadcast"):
            verify(pod.NETWORK_PAIR, [send, receive], omit_case="Broadcast")
        for replacement in (
            ("comm 0x10 nRanks", "comm 0x11 nRanks"),
            ("nRanks 02", "nRanks 03"),
            ("comm 0x10 nRanks 02", ""),
            ("rank 1 nranks 2", "rank 0 nranks 2"),
            ("Init COMPLETE", "Init START"),
        ):
            with self.subTest(replacement=replacement):
                with self.assertRaisesRegex(pod.GateError, "AllReduce"):
                    verify(pod.NETWORK_PAIR, [send, receive], replacement=replacement)
        with self.assertRaisesRegex(pod.GateError, "RCCL busId"):
            verify(
                pod.MIXED_POD, [local, remote], replacement=("busId 4000", "busId 3000")
            )
        with self.assertRaisesRegex(pod.GateError, "P2P busId"):
            verify(pod.MIXED_POD, [local.replace("3000", "4000"), remote])
        result = verify(pod.MIXED_POD, [local, remote])
        self.assertEqual(result["bus_id"], "4000")
        self.assertEqual(result["comm_ids"]["AllReduce"], "0x20")
        for profile, channels in (
            (pod.NETWORK_PAIR, [receive]),
            (pod.NETWORK_PAIR, [send, receive, local]),
            (pod.NETWORK_PAIR, [send, receive.replace("[receive]", "[send]")]),
            (pod.NETWORK_PAIR, [send.replace("[send]", "[receive]"), receive]),
            (pod.MIXED_POD, [local]),
            (pod.MIXED_POD, [remote]),
            (pod.MIXED_POD, [local, "0[0] -> 2[0] [send] via NET/Socket/0"]),
            (pod.MIXED_POD, [local, "1[0] -> 8[0] [send] via NET/Socket/0"]),
            (pod.MIXED_POD, [remote, "1[0] -> 1[0] via P2P/IPC"]),
            (pod.MIXED_POD, [remote, "0[0] -> 1[0] via P2P/IPC"]),
            (pod.MIXED_POD, [remote, local.replace("IPC", "CUMEM")]),
            (pod.MIXED_POD, [remote, local.replace("IPC", "direct pointer")]),
        ):
            with self.subTest(profile=profile, channels=channels):
                with self.assertRaises(pod.GateError):
                    verify(profile, channels)

    def test_communicator_id_agrees_across_ranks_per_case_and_size(self):
        ranks = [
            {"rank": rank, "size_elements": size, "comm_ids": {"Broadcast": hex(size)}}
            for rank in range(2)
            for size in pod.SIZES
        ]
        pod.verify_communicators(ranks)
        ranks[-1]["comm_ids"]["Broadcast"] = "0x1234"
        with self.assertRaisesRegex(pod.GateError, "commId"):
            pod.verify_communicators(ranks)

    def test_sigterm_during_spawn_reaps_launcher_and_stops_next_launch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / "config.json"
            nodes = [{"id": f"node{i}", "gpus": [{"gpu_id": i}]} for i in range(2)]
            config.write_text(json.dumps({"system": {"nodes": nodes}}))
            launcher = root / "launcher.py"
            launcher.write_text("import time\ntime.sleep(10)\n")
            args = argparse.Namespace(
                qemu=launcher,
                kernel=launcher,
                initramfs=launcher,
                rocjitsu=launcher,
                driver_module=launcher,
                driver_source=launcher,
                rank_binary=launcher,
                guest_rank_sha256=None,
                config=config,
                guest_launcher=launcher,
                output=root / "run",
                mcast_group="239.192.14.1",
                timeout=5,
                network_only=True,
            )
            previous = signal.getsignal(signal.SIGTERM)
            spawn = subprocess.Popen

            def cancel(*args, **kwargs):
                process = spawn(*args, **kwargs)
                self.addCleanup(process.wait)
                self.addCleanup(process.kill)
                self.assertNotEqual(signal.getsignal(signal.SIGTERM), previous)
                signal.raise_signal(signal.SIGTERM)
                return process

            with mock.patch.object(pod.socket, "socket"), mock.patch.object(
                subprocess, "Popen", side_effect=cancel
            ):
                result = pod.run(args)
            self.assertEqual(signal.getsignal(signal.SIGTERM), previous)
            self.assertEqual(result["status"], "FAIL")
            self.assertIn("SIGTERM", result["failure"])
            self.assertEqual(result["node_statuses"], [-signal.SIGTERM])


if __name__ == "__main__":
    unittest.main()
