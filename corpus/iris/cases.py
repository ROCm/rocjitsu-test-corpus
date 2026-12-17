# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT
"""Functional corpus points for the unmodified upstream benchmark drivers."""

from dataclasses import dataclass
import math


CDNA = ("gfx942", "gfx950")
TDM = ("gfx1250",)


@dataclass(frozen=True)
class Case:
    module: str
    function: str
    axes: dict[str, int | str]
    targets: tuple[str, ...] = CDNA

    @property
    def name(self):
        family = self.module.split(".")[0]
        parts = [family, self.function]
        for key in ("backend", "variant"):
            if key in self.axes:
                parts.append(str(self.axes[key]))
        return ".".join(parts)

    def validate(self, records):
        if not isinstance(records, list) or len(records) != 1:
            raise ValueError(
                f"expected one Iris record for {self.name}, got {records!r}"
            )
        record = records[0]
        if not isinstance(record, dict):
            raise ValueError(f"invalid Iris record for {self.name}: {record!r}")
        expected = {key: str(value) for key, value in self.axes.items()}
        if (
            record.get("benchmark") != self.function
            or record.get("params") != expected
            or record.get("world_size") != self.axes["num_ranks"]
        ):
            raise ValueError(f"unexpected Iris record for {self.name}: {record!r}")
        if record.get("skipped"):
            raise ValueError(f"Iris skipped {self.name}: {record.get('skip_reason')}")
        samples = record.get("local_times_ms")
        if not isinstance(samples, list) or len(samples) != 1:
            raise ValueError(f"expected one rank-zero timing, got {samples!r}")
        fastest = record.get("min_time_ms")
        slowest = record.get("gpu_time_ms")
        for ms in (fastest, slowest, *samples):
            if type(ms) not in (float, int) or not math.isfinite(ms) or ms <= 0:
                raise ValueError(f"invalid Iris timing in {record!r}")
        if not fastest <= samples[0] <= slowest:
            raise ValueError(f"inconsistent cross-rank Iris timing in {record!r}")


def inventory():
    ccl = dict(num_ranks=2, M=256, N=256, dtype="float16")
    for backend, variant in (
        ("rccl", "persistent"),
        ("iris", "persistent"),
        ("iris", "gluon"),
        ("iris", "tdm"),
    ):
        yield Case(
            "ccl.bench_all_gather",
            "all_gather",
            dict(ccl, backend=backend, variant=variant, comm_sms=64),
            TDM if variant == "tdm" else CDNA,
        )
    for backend in ("iris", "rccl"):
        yield Case(
            "ccl.bench_all_reduce",
            "all_reduce",
            dict(ccl, backend=backend, variant="two_shot"),
        )

    vllm = dict(num_ranks=8, M=32, N=2880, dtype="bfloat16")
    yield Case("ccl.bench_all_reduce_vllm", "rccl_all_reduce", vllm)
    for variant in ("two_shot", "ring", "one_shot"):
        yield Case(
            "ccl.bench_all_reduce_vllm", "iris_all_reduce", dict(vllm, variant=variant)
        )

    for backend, variant in (
        ("rccl", "persistent"),
        ("iris", "persistent"),
        ("iris", "tdm"),
    ):
        yield Case(
            "ccl.bench_all_to_all",
            "all_to_all",
            dict(
                ccl,
                backend=backend,
                variant=variant,
                comm_sms=64,
                block_size_m=128,
                num_stages=6,
            ),
            TDM if variant == "tdm" else CDNA,
        )
    for variant in ("two_shot", "tdm"):
        yield Case(
            "ccl.bench_reduce_scatter",
            "reduce_scatter",
            dict(ccl, variant=variant, comm_sms=64, num_stages=0),
            TDM if variant == "tdm" else CDNA,
        )

    yield Case("examples.bench_all_gather", "all_gather", ccl)
    gemm = dict(ccl, K=256)
    for direction in ("pull", "push"):
        fn = "all_gather_gemm_" + direction
        yield Case("examples.bench_" + fn, fn, gemm)
    yield Case(
        "examples.bench_flash_decode",
        "flash_decode",
        dict(num_ranks=2, kv_len=128, num_heads=16, head_dim=128, num_seqs=1),
    )
    yield Case(
        "examples.bench_moe",
        "moe",
        dict(
            num_ranks=2,
            batch_per_expt=4,
            d_model=128,
            n_expts_tot=8,
            n_expts_act=2,
            dtype="bfloat16",
        ),
    )

    yield Case("ops.bench_all_gather_matmul", "rccl_all_gather_matmul", gemm)
    # The fetchers publish every K flag when the M tiles fill a complete group.
    yield Case(
        "ops.bench_all_gather_matmul",
        "all_gather_matmul_hbm_buffer",
        dict(gemm, num_ranks=8, M=1024, K=2048),
    )
    local_gemm = dict(num_ranks=2, M_local=256, N=256, K=256, dtype="float16")
    yield Case("ops.bench_matmul_all_gather", "matmul_all_gather", local_gemm)
    for prefix, dims, modes in (
        (
            "all_gather_matmul",
            dict(gemm, num_ranks=8, K=4096),
            ("host", "host_prepost", "device"),
        ),
        (
            "matmul_all_gather",
            dict(local_gemm, num_ranks=8, K=2048),
            ("host", "device"),
        ),
    ):
        fn = prefix + "_copy_engine"
        for mode in modes:
            yield Case("ops.bench_" + fn, fn + "_" + mode, dims)
    for variant in ("atomic", "two_shot"):
        yield Case(
            "ops.bench_matmul_all_reduce",
            "matmul_all_reduce",
            dict(gemm, variant=variant),
        )
    stages = dict(gemm, M=32)
    yield Case("ops.bench_matmul_all_reduce_stages", "unfused_mm_allreduce", stages)
    for variant in ("atomic", "two_shot", "one_shot"):
        yield Case(
            "ops.bench_matmul_all_reduce_stages",
            "fused_gemm_allreduce",
            dict(stages, variant=variant, bm=32, bn=64),
        )


CASES = {case.name: case for case in inventory()}
