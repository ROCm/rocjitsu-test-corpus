# Vulkan compute, texel-buffer, and storage-image CTS

This opt-in `vulkan` suite runs an exact selection from Khronos VK-GL-CTS at
`93bca01861b0e3ef3c387027a9791e6d065f900c`. It covers RDNA1
(`gfx1010`, RX 5700 XT), RDNA2 (`gfx1030`, RX 6800 XT), RDNA3 (`gfx1100`,
W7900), RDNA3.5 (`gfx1151`, Radeon 8060S), and RDNA4 (`gfx1201`, R9700). It is separate
from the HIP `cts` suite.

The checked-in lists come from the compute/buffer qualification accompanying
ROCm/rocm-systems #11939, #11941 and #11942:

- `compute.txt`: 747 selected buffer compute, subgroup, SPIR-V and memory-model
  cases that passed on all three physical devices.
- `texel-buffer.txt`: 2,543 buffer load/store/atomic cases. These use the buffer
  instruction path despite their upstream `dEQP-VK.image.*` names.
- `compute-extended.txt` and `storage-image.txt`: additional compute and
  storage-image cases qualified on the physical W7900, Radeon 8060S, and R9700
  and on their rocjitsu configurations. Use `--case extended` for both lists
  or `--case storage-image` for the additional image cases.
- `unsupported-gfx*.txt`: `*` patterns for cases reported as `NotSupported`.
  The gfx1010 and gfx1030 baselines come from Mesa RADV 25.2.8 and 26.3.1
  on the simulated RX 5700 XT and RX 6800 XT. Both skip the same 600 cases. The RDNA3,
  RDNA3.5, and RDNA4 baselines come from the physical GPUs with Mesa RADV
  25.2.8 and libdrm 2.4.125. The adapter expands
  patterns against `compute.txt` and `texel-buffer.txt` and rejects any pattern
  with zero matches. Unit tests check the count and digest of each expanded set
  against the recorded per-target baseline.
- `smoke.txt`: ten representative compute and texel-buffer cases.
- `stress.txt`: twelve maximum-workgroup/LDS cases for separate timing and
  optional selection with `--case stress`. `--case ci` selects the other
  4,814 cases on each target.
- `excluded-graphics.txt`: four cases from the original 751-case compute
  selection that also initialize images. They are excluded from `compute.txt`
  because image initialization is outside this buffer-only selection. They are
  not expected `NotSupported` results.

The three excluded `non_semantic_info` cases always upload a storage image in
`getComputeShaderSpec`/`SpvAsmComputeShaderInstance::queuePass`. The excluded
`compute_shader_derivatives` case clears sampled-image mip levels before its
compute dispatch. With unmodified CTS, these operations use the universal queue;
RADV 25.2.8 implements them with graphics draws. These are valid CTS operations
outside this buffer selection. No upstream queue-selection patch is applied.

Graphics draws, display, and general Vulkan conformance are outside this
selection. The selection lists contain exact names. Every selected case is
executed, including the known unsupported cases.
An unexpected `NotSupported`, missing result, warning, crash or timeout fails.
Known unsupported results are reported as pytest skips; a newly supported case
must pass. With the recorded driver, expect:

| Selection | RDNA3 | RDNA3.5 | RDNA4 |
| --- | --- | --- | --- |
| CI | 4,225 passes / 589 skips | 4,225 passes / 589 skips | 4,249 passes / 565 skips |
| Full | 4,237 passes / 589 skips | 4,237 passes / 589 skips | 4,261 passes / 565 skips |

On simulated RDNA1 and RDNA2, the CI selection passes 4,214 cases and skips
600 on each target. All 1,536 cases in the expansion pass.

The expansion adds 199 compute cases, including indirect dispatch and
subgroups, and 1,337 image cases. The image coverage includes 1,170
storage-image atomics, 96 size queries, and 71 store, copy, barrier, and
memory-qualifier cases.
Every addition must pass. The expanded inventory contains 4,826 cases,
including the twelve stress cases.

New names in the compute, texel-buffer, or storage-image lists join `--case ci`
unless they are also listed in `stress.txt`.

## Build once

On Ubuntu 24.04, install system userspace and build tools:

```sh
sudo apt-get update
sudo apt-get install -y build-essential cmake ninja-build git pkg-config \
  libdrm-dev libdrm-amdgpu1 libpng-dev libvulkan1 mesa-vulkan-drivers
uv venv .venv
uv pip install --python .venv/bin/python -r corpus/vulkan/requirements.txt
source .venv/bin/activate
bash scripts/build_vulkan_cts.sh
```

Use Mesa 25.2.8 or newer and libdrm 2.4.125 or newer, including support for RDNA4.
The builder fetches the pinned upstream commit and its pinned dependencies,
builds the unmodified headless `deqp-vk` target in Release mode, and keeps its
data alongside the executable. Tracked source modifications are rejected.
CTS chooses its queues normally, including graphics-capable queues for compute
tests. This is a regression selection, not a Vulkan conformance run.

The builder can be rerun without rebuilding unchanged files. The default
directory is `.build/vulkan-cts`; pass another directory as its first argument.
No GPU, display server, ROCm SDK or graphics session is needed to build CTS.

## Publish a prebuilt CTS

The **Publish prebuilt artifacts** workflow runs on each push to `develop`,
building the pushed head commit. It can also be dispatched manually. It runs on
Ubuntu 24.04 x86-64 with GCC 13 and CMake 3.31.10; it does not require a GPU or
ROCm SDK.

The workflow publishes a prerelease named
`prebuilt-<full-corpus-commit>`. Component and platform names belong to the
assets, allowing other prebuilt dependencies to share the release. For CTS, the
assets are `vulkan-cts-linux-x64.tar.gz`, `vulkan-cts-LICENSE`,
and the shared `SHA256SUMS`. Existing releases are not overwritten. Commit
changes to the build settings or packaging to publish a new version. The
workflow performs no GPU qualification; consumers must still run their selected
CTS cases.

Consumers can reuse an existing release when only the case lists, supported
targets, or expected results change. Pin the full commit of the release that
built the binary and verify its checksum. A new CTS revision or a change to
the build recipe needs a corresponding binary.

Download the release assets, then verify and extract CTS from the root of a
compatible Ubuntu 24.04 x86-64 corpus checkout:

```sh
sha256sum --check SHA256SUMS
tar -xzf vulkan-cts-linux-x64.tar.gz
```

The archive preserves the default binary and data paths, so the suite needs
no path overrides. Use the build script in a separate directory if you also
need to rebuild CTS locally.

## Run on hardware

From this checkout, with its Python environment active, select Mesa RADV and run
CTS directly:

```sh
export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/radeon_icd.json
python -m pytest tests/test_corpus.py --suite vulkan --target gfx1100 \
  --case smoke -n 4 --artifact-directory .pytest-artifacts/vulkan-gfx1100 \
  --junitxml .pytest-artifacts/vulkan-gfx1100/junit.xml
```

Some distributions name the ICD manifest `radeon_icd.x86_64.json` instead.
The qualified devices are W7900 (`gfx1100`, PCI ID `0x7448`), Radeon 8060S
(`gfx1151`, PCI ID `0x1586`), and R9700 (`gfx1201`, PCI ID `0x7551`). Use the
matching value in `--target` and the artifact paths. To select a physical GPU
on a multi-GPU host, use Mesa's
[`DRI_PRIME`](https://docs.mesa3d.org/envvars.html#envvar-DRI_PRIME), for example
`DRI_PRIME='pci-0000_03_00_0!'` with your GPU's PCI address. The `!` exposes only
that GPU to Vulkan. The adapter preserves device-selection environment variables.

Use `--case ci` for the CI selection. Omit `--case smoke` for the full inventory
for the target, or use `--case stress` for the twelve expensive cases. Individual
collections and cases also work, such as `--case texel-buffer` or
`--case dEQP-VK.compute.pipeline.basic.copy_ssbo_bounds`.
Pytest-xdist's `-n` option controls concurrent case processes; use `-n 0` to run
serially. Each process executes the same unmodified CTS binary.

`VULKAN_CTS_TIMEOUT` controls each child process's timeout in seconds (600 by
default); the adapter kills its process group on timeout or interruption.
`VULKAN_CTS_BINARY` selects an existing build of the unmodified pinned CTS revision.
`VULKAN_CTS_DATA_DIR` optionally selects the directory containing its `vulkan/`
data subtree, otherwise the executable's directory is used. Each QPA record
must identify the pinned CTS revision, RADV, and the target's PCI ID.

The optional generic `--run-wrapper <command>` prefixes the CTS executable, for
example to run under an external launcher. Without it, the adapter launches
CTS directly. Build requirements, selection and result validation are identical
in both modes; the corpus does not configure the execution environment.

Diagnostics live under the chosen `--artifact-directory`: per-case QPA,
stdout/stderr and JSON with the exact command, case name, binary SHA-256, exit
code and elapsed host time. Hash-based case directories avoid filesystem
filename limits. Give concurrent runs separate artifact directories and
`--junitxml` paths.

Validate the adapter without a GPU or CTS build with:

```sh
python -m pytest tests/test_vulkan_suite.py -q
```

Upstream build documentation:
[Vulkan CTS README](https://github.com/KhronosGroup/VK-GL-CTS/blob/93bca01861b0e3ef3c387027a9791e6d065f900c/external/vulkancts/README.md).
Driver documentation: [Mesa RADV](https://docs.mesa3d.org/drivers/radv.html).
