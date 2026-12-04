# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

"""Checks for the evidence collected by the guest workload runner."""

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
            run_workload.check_recovery(output, require_pba=True)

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


if __name__ == "__main__":
    unittest.main()
