from __future__ import annotations

import hashlib
import json

import pytest

from support.define_contracts import BuildResult, RunContext, TargetSpec
from test_suites import vulkan

NAME = "dEQP-VK.compute.pipeline.basic.copy_ssbo_bounds"


def qpa(status="Pass", name=NAME, device_id="0x7448"):
    return f"""#sessionInfo releaseName {vulkan.CTS_REVISION}
#sessionInfo vendorID 0x1002
#sessionInfo deviceID {device_id}
#sessionInfo deviceName Test device (RADV)
#beginSession
#beginTestCaseResult {name}
<?xml version="1.0" encoding="UTF-8"?>
<TestCaseResult CasePath="{name}"><Result StatusCode="{status}">detail</Result></TestCaseResult>
#endTestCaseResult
#endSession
"""


@pytest.mark.parametrize(
    "target,unsupported_count,unsupported_digest",
    [
        (
            "gfx1010",
            600,
            "eecd88c79af4bdf79204f360340aaea63509771aed52187e0d6d682b94d583d2",
        ),
        (
            "gfx1030",
            600,
            "eecd88c79af4bdf79204f360340aaea63509771aed52187e0d6d682b94d583d2",
        ),
        (
            "gfx1100",
            589,
            "6630ad4abf9a2e737651fb509c327515f7f1e61a961b0c47a8f98f08263ac34b",
        ),
        (
            "gfx1151",
            589,
            "6630ad4abf9a2e737651fb509c327515f7f1e61a961b0c47a8f98f08263ac34b",
        ),
        (
            "gfx1201",
            565,
            "0e3b94b715130f9ccde66b9fce11632fcf4ee8b78bd6b8c7781f111731c84e17",
        ),
    ],
)
def test_inventory(target, unsupported_count, unsupported_digest):
    cases = vulkan.discover(TargetSpec(target), list(vulkan.default_config_files()))
    assert len({case.id for case in cases}) == len(cases)
    assert len(cases) == 4826
    assert sum("ci" in case.selector_names for case in cases) == 4814
    cases = [case for case in cases if "extended" not in case.selector_names]
    assert len(cases) == 3290
    assert (
        sum(case.metadata["allow_not_supported"] for case in cases) == unsupported_count
    )
    assert sum("smoke" in case.selector_names for case in cases) == 10
    assert sum("stress" in case.selector_names for case in cases) == 12
    assert sum("ci" in case.selector_names for case in cases) == 3278
    assert sum(case.collection == "compute" for case in cases) == 747
    for case in cases:
        if "stress" in case.selector_names:
            assert case.collection == "compute"
        if case.collection == "texel-buffer":
            assert case.metadata["name"].startswith("dEQP-VK.image.")
            assert ".buffer." in case.metadata["name"]
    names = {case.metadata["name"] for case in cases}
    unsupported = vulkan.read_unsupported(
        vulkan.CORPUS_ROOT / f"unsupported-{target}.txt", names
    )
    # Freeze the per-target baseline, including membership: equal counts
    # alone would miss patterns that accidentally swap supported/unsupported cases.
    expanded = "\n".join(sorted(unsupported)) + "\n"
    assert hashlib.sha256(expanded.encode()).hexdigest() == unsupported_digest
    assert set(vulkan.read_cases(vulkan.CORPUS_ROOT / "smoke.txt")) <= names
    excluded = set(vulkan.read_cases(vulkan.CORPUS_ROOT / "excluded-graphics.txt"))
    assert len(excluded) == 4
    assert excluded.isdisjoint(names)


@pytest.mark.parametrize(
    "collection,count,digest",
    [
        (
            "compute",
            199,
            "51b606569a7331452f92c80d3ca1be65474bbc56f1dd59b08977dd47bb6a3f56",
        ),
        (
            "storage-image",
            1337,
            "1459d5ea50f7bda92e7b3d487dcde21b0b7ada784706cecbd4341cc2bc54b443",
        ),
    ],
)
@pytest.mark.parametrize("target", vulkan.TARGET_DEVICES)
def test_extended_inventory(target, collection, count, digest):
    cases = vulkan.discover(TargetSpec(target), list(vulkan.default_config_files()))
    additional = [
        case
        for case in cases
        if case.collection == collection and "extended" in case.selector_names
    ]
    assert len(additional) == count
    assert all("ci" in case.selector_names for case in additional)
    assert all(
        ("gfx1151-extra" in case.selector_names) == (target == "gfx1151")
        for case in additional
    )
    assert not any(case.metadata["allow_not_supported"] for case in additional)
    names = "\n".join(sorted(case.metadata["name"] for case in additional)) + "\n"
    assert hashlib.sha256(names.encode()).hexdigest() == digest


def test_unsupported_patterns_are_scoped_to_inventory(tmp_path):
    path = tmp_path / "unsupported.txt"
    path.write_text("dEQP-VK.image.*.buffer.r32_*\n")
    names = {
        "dEQP-VK.image.store.buffer.r32_sfloat",
        "dEQP-VK.image.store.buffer.r16_sfloat",
    }
    assert vulkan.read_unsupported(path, names) == {
        "dEQP-VK.image.store.buffer.r32_sfloat"
    }
    with pytest.raises(ValueError, match="exact CTS case names"):
        vulkan.read_cases(path)
    with pytest.raises(ValueError, match="matches no selected cases"):
        vulkan.read_unsupported(path, {NAME})
    path.write_text("dEQP-VK.image.[ab]\n")
    with pytest.raises(ValueError, match="Invalid CTS unsupported pattern"):
        vulkan.read_unsupported(path, names)


def test_compute_only_collection_keeps_full_unsupported_inventory():
    cases = vulkan.discover(TargetSpec("gfx1100"), [vulkan.CORPUS_ROOT / "compute.txt"])
    assert len(cases) == 747
    assert not any(case.metadata["allow_not_supported"] for case in cases)


def test_unsupported_target_fails_collection():
    with pytest.raises(
        ValueError,
        match="Vulkan CTS supports only gfx1010, gfx1030, gfx1100, gfx1151, gfx1201",
    ):
        vulkan.discover(TargetSpec("gfx1250"), [])


@pytest.mark.parametrize(
    "target,device_id",
    [
        ("gfx1010", "0x731f"),
        ("gfx1030", "0x73bf"),
        ("gfx1100", "0x7448"),
        ("gfx1151", "0x1586"),
        ("gfx1201", "0x7551"),
    ],
)
def test_expected_results(target, device_id):
    assert vulkan.check_result(qpa(device_id=device_id), NAME, target, False) == "Pass"
    assert (
        vulkan.check_result(
            qpa("NotSupported", device_id=device_id), NAME, target, True
        )
        == "NotSupported"
    )
    # A driver gaining support is allowed; capability loss is not.
    assert vulkan.check_result(qpa(device_id=device_id), NAME, target, True) == "Pass"


@pytest.mark.parametrize(
    "status", ["Fail", "InternalError", "Crash", "QualityWarning", "NotSupported"]
)
def test_nonpassing_result_fails(status):
    with pytest.raises(RuntimeError, match="CTS"):
        vulkan.check_result(qpa(status), NAME, "gfx1100", False)


@pytest.mark.parametrize(
    "log",
    [
        "",
        qpa().replace("#endSession", ""),
        qpa().replace("#endTestCaseResult", ""),
        qpa() + qpa(),
        qpa(name="dEQP-VK.other"),
        qpa().replace("0x7448", "0x7551"),
        qpa().replace("0x1002", "0x1234"),
        qpa().replace("RADV", "llvmpipe"),
        qpa().replace(vulkan.CTS_REVISION, "wrong-revision"),
        qpa().replace('CasePath="' + NAME, 'CasePath="wrong'),
    ],
)
def test_incomplete_or_wrong_run_fails(log):
    with pytest.raises(RuntimeError):
        vulkan.check_result(log, NAME, "gfx1100", False)


def test_runtime_rejects_stale_log_and_times_out(tmp_path, monkeypatch):
    case = next(
        case
        for case in vulkan.discover(
            TargetSpec("gfx1100"), list(vulkan.default_config_files())
        )
        if case.metadata["name"] == NAME
    )
    context = RunContext(
        repo_root=tmp_path,
        artifact_directory=tmp_path / "artifacts",
        skip_all_runs=False,
    )
    binary = tmp_path / "deqp-vk"
    binary.write_text("#!/bin/sh\nexit 0\n")
    binary.chmod(0o755)
    result = BuildResult(build_dir=tmp_path, executable_path=binary)
    with pytest.raises(RuntimeError, match="diagnostics"):
        vulkan.run(case, result, context)
    run_dir = next((context.artifact_directory / "vulkan/gfx1100").iterdir())
    (run_dir / "results.qpa").write_text(qpa())
    with pytest.raises(RuntimeError, match="diagnostics"):
        vulkan.run(case, result, context)
    assert not (run_dir / "results.qpa").exists()
    binary.write_text("#!/bin/sh\nsleep 30 &\nwait\n")
    monkeypatch.setenv("VULKAN_CTS_TIMEOUT", "0.05")
    with pytest.raises(RuntimeError, match="timed out"):
        vulkan.run(case, result, context)
    assert json.loads((run_dir / "run.json").read_text())["timed_out"]
