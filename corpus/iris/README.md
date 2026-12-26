# Iris multi-GPU benchmarks

The `iris` corpus suite runs the benchmarks from a separate ROCm/iris source
tree. The corpus defines the regression points and checks each result. Iris
supplies the drivers, tuning tables, example kernels and runtime. Its Python
wheel only packages the `iris` module. The regression points cover every
upstream benchmark registration across collectives, fused
operators and examples, including RCCL controls and host-, preposted- and
device-initiated SDMA copies. The CDNA cases target gfx942 and gfx950. The
three TDM collectives target gfx1250.

Install a ROCm-enabled PyTorch and Triton with code objects for the target.
The tested Python 3.12 environment uses PyTorch
`2.14.0a0+rocm10.1.0a20260812`, the matching architecture-specific
`amd-torch-device-gfx*` and `rocm-sdk-device-gfx*` wheels and Triton `3.8.0+git675c5987.rocm10.1.0a20260812`.
The Gluon kernels use AMD device utilities and gfx1250 TDM stores.
From the corpus root, prepare the pinned Iris checkout and install its
dependencies into the worker environment. The SDMA extra selects XIO, and
Iris pins TritonBLAS. Point `ROCM_PATH`, `HIP_PATH`
and `LD_LIBRARY_PATH` at the same ROCm SDK for all workers. A wheel-based
SDK exposes that prefix under `site-packages/_rocm_sdk_devel`.

```sh
export IRIS_SOURCE_DIR=/path/to/iris
revision=$(cat corpus/iris/revision.txt)
git clone https://github.com/ROCm/iris.git "$IRIS_SOURCE_DIR"
git -C "$IRIS_SOURCE_DIR" checkout --detach "$revision"
python -m pip install "${IRIS_SOURCE_DIR}[sdma]"
```

An existing checkout at that revision works too. For an offline guest, install
the dependencies during image preparation and stage the exact source from the
host checkout. Here `guest_root` points to the mounted image.

```sh
mkdir -p "$guest_root/opt/iris"
git -C "$IRIS_SOURCE_DIR" archive "$revision" | tar -x -C "$guest_root/opt/iris"
```

Set `IRIS_SOURCE_DIR=/opt/iris` in the guest environment. The runner uses
the supplied files directly. To audit the corpus inventory against the
upstream registrations, run `pytest tests/test_iris_suite.py` with
`IRIS_SOURCE_DIR` set.

For gfx942 and gfx950 guests with direct KFD scheduling, install the XIO
wheel built with the two patches in rocjitsu's `docs/qemu-vfio.md`
(“Iris SDMA queues in a guest”). Set `HSA_ENABLE_SDMA=0` in eight-GPU
guests to reserve the 16 queues on each device for XIO. Set
`HSA_ENABLE_SDMA_COPY_SIZE_OVERRIDE=0` for the Iris runs. The general
IREE and kernel suites can use a separate ROCm 7.14 SDK.

In the rocjitsu source tree, generate a matching multi-GPU configuration.
The VFIO guest boot arguments should include `amdgpu.vramlimit=4096` to
match the 4 GiB aperture per GPU. The same JSON supplies peer links to
the rocjitsu daemon.

```sh
python3 scripts/make-iris-config.py --target gfx950 --ranks 8 \
  --output /tmp/iris-gfx950-8.json
```

Run pytest in the guest with its stock AMDGPU/KFD driver, or supply a rocjitsu
daemon wrapper on the host. The wrapper must start all ranks in the same
simulated system with peer-accessible GPUs. An eight-device config can run
both sizes. With a two-device config, select `--case ranks2`. The cases
requiring eight devices select `ranks8`.

The local loopback interface must be up. The stock-guest runs and daemon
runs used these settings for the single-host process group and RCCL.

```sh
export GLOO_SOCKET_IFNAME=lo NCCL_SOCKET_IFNAME=lo
export NCCL_CUMEM_ENABLE=0 NCCL_MAX_NCHANNELS=2
export IRIS_ALLOCATOR=torch HSA_NO_SCRATCH_RECLAIM=1
export HSA_ENABLE_SDMA_COPY_SIZE_OVERRIDE=0

pytest tests/test_corpus.py --target gfx950 --suite iris \
  --run-wrapper "rocjitsu --daemon --config /tmp/iris-gfx950-8.json --"

# Inside a guest with the prepared Iris tree
export IRIS_SOURCE_DIR=/opt/iris
pytest tests/test_corpus.py --target gfx950 --suite iree,kernels,iris

# Guest image with Python and Iris but without pytest
python corpus/iris/run.py --target gfx950 --case ccl.all_reduce.iris.two_shot \
  --output /tmp/iris-all-reduce.json
```

When Iris is installed in a separate environment, pass
`--iris-python /path/to/venv/bin/python` to pytest. Each point checks every
selected device's architecture before launch. A successful point requires worker success and one non-skipped JSON
record with matching benchmark, rank count and axes and finite, positive
timings. Pytest stores the upstream JSON and subprocess log under
`.pytest-artifacts/iris/<target>/<case>/`. The headline duration is the
slowest rank median. The single rank-zero sample must fall between the
fastest and slowest ranks, and both reported bounds must be positive.

The functional corpus uses fixed tensor shapes and a single timed iteration.
For the upstream size, rank and dtype sweeps, run the driver from
`$IRIS_SOURCE_DIR`, for example `python -m benchmark.ccl.bench_all_reduce`.
