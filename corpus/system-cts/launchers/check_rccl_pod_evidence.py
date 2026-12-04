# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

from pathlib import Path
import tempfile
import unittest

import rccl_pod_vfio as pod


class PodEvidenceTest(unittest.TestCase):
    def test_guest_requires_its_nic_local_gpu_and_successful_rank_exit(self):
        size = pod.NETWORK_PAIR.sizes[0]
        driver_hash = "1" * 64
        records = [
            f"pod: node=1 gpu_count=1 driver_sha256={driver_hash}",
            "pod: node=1 nic_ip=10.77.0.2 peer=10.77.0.1 PASS",
            f"pod: rank=1 size={size} exit=0",
            f"pod: === rank=1 size={size} log ===",
            f"pod: rank=1 gpu=0 size={size} begin",
            "pod: node=1 result=PASS",
        ]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "guest.log"
            path.write_text("\n".join(records))
            sections = pod.guest_sections(path, 1, driver_hash, pod.NETWORK_PAIR)
            self.assertEqual(set(sections), {(1, size)})
            for index, replacement in (
                (0, f"pod: node=1 gpu_count=2 driver_sha256={driver_hash}"),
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
                        pod.guest_sections(path, 1, driver_hash, pod.NETWORK_PAIR)

    def test_channel_belongs_to_reported_rank_and_transport(self):
        rank = 1

        send = "1[0] -> 0[0] [send] via NET/Socket/0"
        receive = "0[0] -> 1[0] [receive] via NET/Socket/0"
        local = "1[4000] -> 0[3000] via P2P/IPC"
        remote = "1[0] -> 2[0] [send] via NET/Socket/0"

        def verify(profile, channels, omit_case=""):
            size = profile.sizes[0]
            records = []
            for case in pod.CASES:
                records.append(f"[ RUN ] RcclTest.{case}")
                if case != omit_case:
                    records.extend(
                        "NCCL INFO Channel 00/0 : " + line for line in channels
                    )
                for iteration in range(pod.ITERATIONS):
                    records.append(
                        f"RCCL payload case={case} rank={rank} iter={iteration} elements={size}"
                    )
                records.append(f"[ OK ] RcclTest.{case}")
            records.append("[ PASSED ] 5 tests.")
            return pod.verify_rank(
                "\n".join(records), rank, size, rank // profile.gpus_per_node, profile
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


if __name__ == "__main__":
    unittest.main()
