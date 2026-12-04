# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Exercise the shared-daemon launcher with stand-in ranks."""

import contextlib
import io
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import unittest
from unittest import mock

import run_daemon

FAKE_ROCJITSU = """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import signal
import socket
import sys
import time

endpoint = os.environ["ROCJITSU_RUNTIME_DIR"]
if sys.argv[1] == "paths":
    print(json.dumps({"daemon_socket": endpoint}))
elif sys.argv[1] == "--daemon":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(endpoint)
        try:
            server.listen()
            time.sleep(15)
        finally:
            os.unlink(endpoint)
else:
    rank = os.environ["HIP_VISIBLE_DEVICES"]
    assert f"--rank={rank}" in sys.argv
    assert "ROCR_VISIBLE_DEVICES" not in os.environ
    assert "CUDA_VISIBLE_DEVICES" not in os.environ
    assert not any(key.startswith("GTEST_") for key in os.environ)
    mode = sys.argv[sys.argv.index("--config") + 1]
    if mode == "pass":
        print("[       OK ] RcclTest.AllReduce")
    else:
        def stopped(*_):
            print(f"rank {rank} stopped")
            sys.exit(1)
        signal.signal(signal.SIGTERM, stopped)
        ready = Path(endpoint).with_name("ready")
        if rank == "0":
            ready.touch()
        elif mode == "fail":
            while not ready.exists():
                time.sleep(0.01)
            sys.exit("communicator setup failed")
        time.sleep(15)
"""


class DaemonLauncherTest(unittest.TestCase):
    def launch(self, mode):
        self.output = io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            cli = Path(directory) / "rocjitsu"
            cli.write_text(FAKE_ROCJITSU)
            cli.chmod(0o755)
            with contextlib.redirect_stdout(self.output):
                run_daemon.main([str(cli), mode, "rank", "AllReduce"])

    def test_inherited_settings_do_not_change_rank_selection(self):
        with mock.patch.dict(
            os.environ,
            HIP_VISIBLE_DEVICES="7",
            ROCR_VISIBLE_DEVICES="0",
            CUDA_VISIBLE_DEVICES="0",
            GTEST_COLOR="yes",
            GTEST_TOTAL_SHARDS="2",
            GTEST_SHARD_INDEX="1",
        ):
            self.launch("pass")
        self.assertEqual(self.output.getvalue().count("RcclTest.AllReduce"), 2)

    def test_failed_peer_reports_both_logs_after_teardown(self):
        with self.assertRaisesRegex(RuntimeError, "rank 1 exited 1"):
            self.launch("fail")
        self.assertIn("communicator setup failed", self.output.getvalue())
        self.assertIn("rank 0 stopped", self.output.getvalue())

    def test_timeout_reports_both_logs_after_teardown(self):
        with mock.patch.object(run_daemon, "RANK_TIMEOUT_SECONDS", 1):
            with self.assertRaises(TimeoutError):
                self.launch("hang")
        for rank in range(2):
            self.assertIn(f"rank {rank} stopped", self.output.getvalue())

    def test_cleanup_never_signals_a_reaped_child(self):
        with mock.patch.object(os, "killpg") as killpg:
            with run_daemon.process(["true"]) as child:
                self.assertEqual(child.wait(timeout=5), 0)
            killpg.assert_not_called()

    def test_sigterm_during_rank_spawn_reaps_all_children(self):
        children = []
        popen = subprocess.Popen

        def spawn(command, **kwargs):
            child = popen(command, **kwargs)
            if kwargs.get("start_new_session"):
                children.append(child)
            # Interrupt after spawning the last rank but before ExitStack owns it.
            if "--rank=1" in command:
                signal.raise_signal(signal.SIGTERM)
            return child

        with mock.patch.object(subprocess, "Popen", spawn):
            with self.assertRaises(SystemExit) as interrupted:
                self.launch("hang")
        self.assertEqual(interrupted.exception.code, 128 + signal.SIGTERM)
        self.assertEqual(len(children), 3)
        for child in children:
            self.assertIsNotNone(child.returncode)


if __name__ == "__main__":
    unittest.main()
