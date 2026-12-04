"""Exercise the gfx1250 launchers without a GPU, IREE or Tensile installation."""

import csv
import os
import shlex
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


def assert_timeout_released_lock(output, lock):
    with (output / "results.csv").open() as stream:
        [case] = csv.DictReader(stream)
    assert (case["status"], case["returncode"]) == ("FAIL", "124")
    # The active tool opened the file. Its lock is released only when it exits.
    assert lock.exists()
    subprocess.run(["flock", "--wait", "1", lock, "true"], check=True)


@pytest.mark.parametrize("tool", ["iree-compile", "matmul"])
def test_source_timeout_stops_active_tool(tmp_path, tool):
    cases = tmp_path / "corpus/iree/matmul"
    cases.mkdir(parents=True)
    (cases / "f16").symlink_to(ROOT / "corpus/iree/matmul/e2e_matmul_gfx1250_dt_f16")
    other = "matmul" if tool == "iree-compile" else "iree-compile"
    (tmp_path / other).symlink_to("/bin/true")
    active_tool = tmp_path / tool
    active_tool.write_text('#!/bin/sh\nexec flock --no-fork "$REPO_ROOT/running" sleep 10\n')
    active_tool.chmod(0o755)
    env_file = tmp_path / "env.sh"
    env_file.write_text('TIMEOUT_SECS=2\nIREE_E2E_MATMUL_TEST="$REPO_ROOT/matmul"\n')
    output = tmp_path / "results"
    result = subprocess.run(
        [
            "bash",
            ROOT / "scripts/run_gfx1250_regression.sh",
            "--only",
            "matmul",
            "--out-dir",
            output,
            env_file,
        ],
        env=dict(
            os.environ,
            REPO_ROOT=str(tmp_path),
            PATH=f"{tmp_path}:{os.environ['PATH']}",
            PYTHON=sys.executable,
        ),
        timeout=15,
    )
    assert result.returncode == 1
    assert_timeout_released_lock(output, tmp_path / "running")


def test_tensile_timeout_stops_numerical_client(tmp_path):
    tensile = tmp_path / "Tensile"
    tensile.mkdir()
    (tensile / "__init__.py").touch()
    (tensile / "Tensile.py").write_text(
        "import subprocess\n"
        "def Tensile(args):\n"
        '    client = args[args.index("--prebuilt-client") + 1]\n'
        "    subprocess.run([client], check=True)\n"
    )
    client = tmp_path / "client"
    client.write_text('#!/bin/sh\nexec flock --no-fork "$LOCK" sleep 10\n')
    client.chmod(0o755)
    env_file = tmp_path / "env.sh"
    env_file.write_text("TIMEOUT_SECS=2\n")
    lock = tmp_path / "running"
    output = tmp_path / "results"
    result = subprocess.run(
        [
            "bash",
            ROOT / "scripts/run_tensile_gfx1250_repro.sh",
            "--numeric",
            "--limit",
            "1",
            "--out-dir",
            output,
            "--tensilelite-root",
            tmp_path,
            "--prebuilt-client",
            client,
            env_file,
        ],
        env=dict(os.environ, PYTHON=sys.executable, LOCK=str(lock)),
        timeout=15,
    )
    assert result.returncode == 1
    assert_timeout_released_lock(output, lock)


def test_listed_source_commands_retain_device_and_matmul_settings(tmp_path):
    tools = tmp_path / "venv" / "bin"
    tools.mkdir(parents=True)
    (tools / "rocm-sdk").write_text('#!/bin/sh\necho "$PWD/sdk"\n')
    (tools / "rocm-sdk").chmod(0o755)
    (tools / "iree-compile").symlink_to("/bin/true")
    (tools / "matmul tool").symlink_to("/bin/echo")
    wrapper = tmp_path / "rocjitsu"
    wrapper.write_text('#!/bin/sh\nshift 3\nexec "$@"\n')
    wrapper.chmod(0o755)
    env_file = ROOT / "env/kmd-so.example.sh"
    env = dict(os.environ, ROCM_VENV="venv", ROCJITSU_EXE="./rocjitsu", PYTHON=sys.executable)
    settings = {
        "DEVICE": "hip://0",
        "IREE_E2E_MATMUL_TEST": "matmul tool",
        "MATMUL_REQUIRE_EXACT_RESULTS": "true",
        "MATMUL_ACCEPTABLE_FP_DELTA": "0.01",
    }
    for key in settings:
        env.pop(key, None)
    lines = subprocess.check_output(
        [
            "bash",
            ROOT / "scripts/run_gfx1250_regression.sh",
            "--list",
            "--out-dir",
            tmp_path / "out",
            env_file,
        ],
        cwd=tmp_path,
        env=dict(env, REPO_ROOT=str(ROOT), **settings),
        text=True,
    ).splitlines()
    e2e = next(line for line in lines if line.startswith("[e2e] "))
    assert "DEVICE=hip://0" in shlex.split(e2e.split(": ", 1)[1])
    matmul = next(line for line in lines if line.startswith("[matmul] e2e_matmul_gfx1250_dt_f16/"))
    command = shlex.split(matmul.split(": ", 1)[1])
    # Rerun exactly what was printed, without the runner's exports. Compilation
    # changes directories, so the relative venv must be resolved when sourced.
    output = subprocess.check_output(
        ["bash", "-c", 'source "$1"; shift; exec "$@"', "_", env_file, *command],
        cwd=tmp_path,
        env=env,
        text=True,
    )
    assert "--device=hip://0" in output
    assert "--require_exact_results=true" in output
    assert "--acceptable_fp_delta=0.01" in output
