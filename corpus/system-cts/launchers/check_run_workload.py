# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

"""Checks for the evidence collected by the guest workload runner."""

import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import run_workload

GPU = "0000:03:00.0"
PEER = "0000:04:00.0"
HIP_PASS = (
    "owner-peer-refetch: first=0x13579bdf hit=0x13579bdf fresh=0x2468ace0 "
    "expected_old=0x13579bdf expected_new=0x2468ace0 result=PASS"
)


class RecoveryTest(unittest.TestCase):
    def check_probe(self, *, during="", outside="", begin=True, pba=1):
        records = [
            outside,
            f"[ 15.10] guest: recovery ib begin {GPU}" if begin else "",
            during,
            "ib ring tests passed.",
            f"[ 15.80] guest: recovery msix {GPU} wptr=0x40->0x60 irq=2,2,3 pba={pba:#x}",
            outside,
            "guest: recovery before",
            HIP_PASS,
            f"guest: recovery request {GPU}",
            f"amdgpu {GPU}: GPU reset begin!. Source:  5",
            f"amdgpu {GPU}: MODE2 reset",
            f"amdgpu {GPU}: GPU reset(1) succeeded!",
            "guest: recovery status 0",
            "guest: recovery after",
            HIP_PASS,
            "guest: recovery PASS",
        ]
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            (output / "guest.log").write_text("\n".join(records))
            run_workload.check_recovery(output)

    def test_later_irq_cannot_hide_fence_fallback(self):
        warning = f"[ 15.62] amdgpu {GPU}: Fence fallback timer expired on ring sdma0.0"
        self.check_probe(outside=warning, during=warning.replace(GPU, PEER))
        with self.assertRaisesRegex(RuntimeError, "Fence fallback"):
            self.check_probe(during=warning)

    def test_requires_probe_start(self):
        with self.assertRaisesRegex(RuntimeError, "Missing IB probe start"):
            self.check_probe(begin=False)

    def test_pending_read_must_report_only_vector_zero(self):
        for value in (0, 0xFFFFFFFF):
            with self.subTest(pba=value), self.assertRaisesRegex(RuntimeError, "PBA="):
                self.check_probe(pba=value)


def peer_logs(runs):
    guest, server = [], []

    def effect(src, dst, op, address):
        server.append(
            f"vfu: committed fabric effect request={len(server) + 1} {src} -> {dst}: "
            f"op={op}, backing_id=1, offset=0, bytes=4, map_id=1, gpu_va={address:#x}, iova=0"
        )

    ports = {GPU: 1250, PEER: 1251}
    for run in range(runs):
        # Reprobe can swap HIP ordinals.
        writer, owner = (PEER, GPU) if run == 0 else (GPU, PEER)
        guest.append(f"peer-write: requester={writer} owner={owner} address=0x3000")
        effect(ports[writer], ports[owner], "write", 0x3000)
        guest.append(HIP_PASS)
        for src, dst in ((GPU, PEER), (PEER, GPU)):
            guest.append(f"host-atomics: requester={src} CAS32=match,mismatch fetch-add64 result=PASS")
            guest.append(f"peer-read: requester={src} owner={dst} first=0xff8 result=PASS")
            for address in (0xFF8, 0xFFC, 0x1000, 0x1004, 0x1FF8, 0x1FFC, 0x2000, 0x2004):
                effect(ports[src], ports[dst], "read", address)
    return "\n".join(guest), "\n".join(server)


class PeerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.output = Path(temp.name)
        self.config = self.output / "gfx1250_mi455x_kmd_4node_2gpu_if.json"
        gpus = [{"location_id": 0x300, "gpu_id": 1250}, {"location_id": 0x400, "gpu_id": 1251}]
        self.config.write_text(json.dumps({"system": {"nodes": [{"id": "node0", "gpus": gpus}]}}))

    def test_both_cas_outcomes_required_for_each_gpu(self):
        guest, server = peer_logs(2)
        server += "\nvfu: fabric effect trace captured=34, dropped=0"
        record = next(line for line in guest.splitlines() if line.startswith("host-atomics:"))
        for bad in ("", record.replace("=match,mismatch", ""), record.replace(GPU, PEER)):
            (self.output / "guest.log").write_text(guest.replace(record, bad, 1))
            with self.subTest(record=bad), self.assertRaisesRegex(RuntimeError, "host-atomics"):
                run_workload.check_peer_effects(self.output, server, self.config, runs=2)

    def test_every_capture_must_be_accounted_for(self):
        guest, server = peer_logs(1)
        (self.output / "guest.log").write_text(guest)
        summary = "\nvfu: fabric effect trace captured=17, dropped=0"
        run_workload.check_peer_effects(self.output, server + summary, self.config, runs=1)
        unmapped = (
            "\nvfu: committed fabric effect request=18 1251 -> 1250: "
            "op=write, backing_id=1, offset=4, bytes=4, map_id=0, gpu_va=0x0, iova=0"
        )
        for tail in (
            "",
            summary + summary,
            summary.replace("dropped=0", "dropped=1"),
            unmapped + summary.replace("captured=17", "captured=18"),
        ):
            with self.subTest(tail=tail), self.assertRaises(RuntimeError):
                run_workload.check_peer_effects(self.output, server + tail, self.config, runs=1)


if __name__ == "__main__":
    unittest.main()
