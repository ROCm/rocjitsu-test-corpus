# Kernel Corpus

Small runnable ROCm corpus for exercising kernels and higher-level library
entry points from upstream projects.

## At a Glance

The corpus keeps runnable cases separate from vendored or extracted upstream
source:

```text
cases/
  <project>/[<architecture>/]<case>/  runner, metadata, and optional overrides/helpers

third_party/
  <project>/             vendored or extracted upstream sources
```

Collected kernel cases:

- [guitar-hero](cases/guitar-hero/README.md): assembly instruction, divergence
  and checkpoint smokes for independent compute workgroups.
- [vgpr-pool](cases/vgpr-pool/): one 512-thread CU-mode workgroup on gfx1151.
  Each thread keeps 192 VGPRs live across a barrier. The host checks each
  value after the barrier. Eight Wave32 waves or four Wave64 waves per SIMD
  consume 1,536 Wave32 registers. This checks that a full pool fits. Rejection
  of oversized groups belongs in simulator tests because they can stall a GPU.
- `hip-stream-k/`:
  - `simple_streamk`
  - `two_tile_streamk`
- `hip-matmul/`:
  - `matmul`
  - `matvec`
- `hipkittens/`:
  - `gemm_bf16fp32_cdna3_64x16`
  - `gemm_bf16fp32_gfx1250_naive`
  - `gemm_bf16fp32_16x32`
  - `gemm_fp8fp32_4wave`
  - `gemm_mxfp8_4wave`
- `rocblas/`:
  - `sgemm`

| Case | Target Arch | Check |
| --- | --- | --- |
| `guitar-hero/guitar_hero_rdna4/guitar_hero_wave32` | `gfx1201`, wave32 | Launch and workgroup-consistency smoke |
| `guitar-hero/guitar_hero_rdna4/guitar_hero_wave64` | `gfx1201`, wave64 | Launch and workgroup-consistency smoke |
| `guitar-hero/guitar_hero_rdna3` | `gfx1100`, wave32 | Launch and workgroup-consistency smoke |
| `guitar-hero/guitar_hero_rdna3_wave64` | `gfx1100`, wave64 | Launch and workgroup-consistency smoke |
| `guitar-hero/guitar_hero_rdna35` | `gfx1151`, wave32 | Launch and workgroup-consistency smoke |
| `guitar-hero/guitar_hero_rdna35_wave64` | `gfx1151`, wave64 | Launch and workgroup-consistency smoke |
| `vgpr-pool` | `gfx1151`, wave32 and wave64 | CPU check of all 512 × 192 register values |
| `guitar-hero/guitar_hero_cdna3` | `gfx942`, wave64 | Launch and workgroup-consistency smoke |
| `guitar-hero/guitar_hero_cdna4` | `gfx950`, wave64 | Launch and workgroup-consistency smoke |
| `guitar-hero/guitar_hero_cdna5` | `gfx1250`, wave32 | Launch and workgroup-consistency smoke |
| `hip-stream-k/simple_streamk` | CDNA3 | Pass |
| `hip-stream-k/two_tile_streamk` | CDNA3 | Pass |
| `hip-matmul/matmul` | CDNA3 | Bug |
| `hip-matmul/matvec` | CDNA3/RDNA4 | Bug |
| `hipkittens/gemm_bf16fp32_cdna3_64x16` | `gfx942` | Pass |
| `hipkittens/gemm_bf16fp32_16x32` | `gfx950` | - |
| `hipkittens/gemm_bf16fp32_gfx1250_naive` | `gfx1250` | - |
| `hipkittens/gemm_fp8fp32_4wave` | `gfx950` | - |
| `hipkittens/gemm_mxfp8_4wave` | `gfx950` | - |
| `rocblas/sgemm` | `gfx950`/`gfx942` | - |

## CMake Presets

`CMakePresets.json` only defines the shared hidden `base` preset. Put local GPU
architecture and the ROCm SDK root in
`CMakeUserPresets.json`, for example:

```json
{
  "version": 8,
  "configurePresets": [
    {
      "name": "local-hip",
      "inherits": "base",
      "cacheVariables": {
        "CMAKE_HIP_ARCHITECTURES": "<gfx target>",
        "ROCM_PATH": "<ROCm SDK root>"
      }
    }
  ],
  "buildPresets": [
    {
      "name": "local-hip",
      "configurePreset": "local-hip"
    }
  ]
}
```

To build only selected backends, add enable flags under `cacheVariables`:

```json
"KERNEL_CORPUS_ENABLE_ALL": "OFF",
"KERNEL_CORPUS_ENABLE_HIP_STREAMK": "ON"
```

`ROCM_PATH` is a CMake cache setting that must point at a ROCm SDK root with
`lib/cmake/hip/hip-config.cmake`. Set it in the user preset's `cacheVariables`
above or with `-DROCM_PATH=<root>`. If the cache entry is empty, CMake uses the
`ROCM_PATH` environment variable or, if that is unset or empty, runs
`rocm-sdk path --root` using the executable on `PATH`; activating a TheRock/ROCm
Python virtual environment makes that environment's SDK discoverable.

Both discovery sources populate the cache entry, so later configures reuse it
without checking the environment or running `rocm-sdk`. If an initial configure
fails the SDK-root check before enabling HIP, recover with
`-DROCM_PATH=<valid root>` or configure afresh. After a successful configure,
switching SDKs requires a fresh build directory or
`cmake --preset local-hip --fresh` with the new root set in the user preset or
via `-DROCM_PATH=<new root>`.
Updating `ROCM_PATH` alone retains cached HIP compiler and package paths from
the original SDK.

<a id="offline-googletest-setup"></a>

The rocBLAS runners prefer an installed GoogleTest package and otherwise fetch
the pinned release. For an offline standalone CMake build, supply a local
GoogleTest checkout with `-DFETCHCONTENT_SOURCE_DIR_GOOGLETEST=<path>`.

Then configure and build with the local preset:

```sh
cmake --preset local-hip
cmake --build --preset local-hip
```

## Third-Party Sources

The ROCm hip-stream-k sources used by the Stream-K runner come from the
extracted source tree in `third_party/hip-stream-k`. See
`third_party/hip-stream-k/NOTICE.md` for the upstream source reference.

The nod-ai hip-matmul sources used by the HIP matmul and matvec runners come
from the extracted source tree in `third_party/hip-matmul`. See
`third_party/hip-matmul/NOTICE.md` for the upstream source reference.

The HipKittens sources used by the MXFP8 GEMM runner come from the extracted
source tree in `third_party/hipkittens`. See
`third_party/hipkittens/NOTICE.md` for the upstream source reference.

## Corpus Layout

Runnable reproducer cases live under `cases/`, with optional architecture
subdirectories. Discovery searches recursively for `case.json`. A case owns its
runner, metadata, and any local source overrides or helper CMake files:

```text
cases/
  <project>/
    <case>/
      runner.cpp|runner.hip
      case.json
      input_sets/*.json
      overrides/<relative/source/path>
      cmake/*.cmake
```

The current Stream-K cases compile against extracted hip-stream-k sources in
`third_party/hip-stream-k`.

The current hip-matmul case-local wrappers compile the upstream self-contained
`matmul.hip` and `matvec.hip` programs from `third_party/hip-matmul`. Those
upstream programs include host runner code that allocates inputs and invokes the
HIP kernels.

The current HipKittens MXFP8 and FP8 cases compile upstream self-contained
4-wave GEMM programs from the HipKittens main branch. The BF16 cases wrap
upstream pybind-oriented kernel sources in standalone kernel corpus HIP runners: one
from the main branch for CDNA4 / `gfx950`, and one from the HipKittens `cdna3`
branch for CDNA3 / `gfx942`. The `gfx1250` case compiles the upstream
BF16 GEMM naive ladder rung with its standalone harness. The wrappers reduce
the default matrix and benchmark sizes for corpus runs.

Use a TheRock ROCm artifact for the ROCm/HIP stack. Point the CMake preset
below at the unpacked artifact's ROCm dist tree that you want to test.

## TheRock Artifact

Download a TheRock artifact for your GPU target, then unpack it somewhere
outside this repository:

```sh
mkdir -p ~/therock-artifacts/<gfx target>
tar -xf <therock artifact>.tar.* -C ~/therock-artifacts/<gfx target>
```

The artifact must provide a ROCm dist tree with the packages needed by this
corpus: HIP runtime, rocPRIM/rocThrust, rocBLAS, and hipBLAS.

`KERNEL_CORPUS_ENABLE_ALL=ON` makes every corpus backend default to enabled. Set it to
`OFF` when configuring a smaller build and enable individual backends with the
options below.

`KERNEL_CORPUS_ENABLE_GUITAR_HERO=ON` and `KERNEL_CORPUS_ENABLE_VGPR_POOL=ON` need `hip` and the SDK assembler and `ld.lld`.
`KERNEL_CORPUS_ENABLE_HIP_STREAMK=ON` needs `hip`, `rocThrust`/`rocPRIM`, and
`rocBLAS` for validation.
`KERNEL_CORPUS_ENABLE_HIP_MATMUL=ON` needs `hip`.
`KERNEL_CORPUS_ENABLE_HIPKITTENS=ON` needs `hip` and an OpenMP-capable host compiler
runtime.
`KERNEL_CORPUS_ENABLE_ROCBLAS=ON` needs `hip`, `rocBLAS`, and GoogleTest; see the
[offline GoogleTest setup note](#offline-googletest-setup) for installed-package
and local-checkout options.

The Stream-K runner is intended for CDNA / gfx9-family targets and is not expected
to work on RDNA targets. Its extracted hip-stream-k kernels use a local fragment
layer backed by clang's `__builtin_amdgcn_mfma_f32_32x32x2f32` and
`__builtin_amdgcn_mfma_f32_32x32x8f16` builtins, so the build no longer fetches
or includes rocWMMA.

## Targets

The CMake project builds the HIP Stream-K runner by default.

Useful run targets:

```sh
cmake --build --preset local-hip --target run_hip_streamk_simple
cmake --build --preset local-hip --target run_hip_streamk_two_tile
cmake --build --preset local-hip --target run_hip_matmul_matvec
```

The hip-matmul runners inherit the upstream environment-variable interface.
Useful variables include `M`, `N`, `K`, `FILTER`, `SKIP_CHECK`,
`BENCHMARK_MIN_MS`, and `FIXED_ITERATIONS`.

The upstream hip-matmul `matmul.hip` runner uses MFMA intrinsics and is only
built for `gfx9`-family HIP architectures. On those targets, the additional run
target is `run_hip_matmul_matmul`.

The HipKittens GEMM runners support CDNA3 / `gfx942`, CDNA4 / `gfx950`, and
`gfx1250` with different upstream sources. On `gfx942`, the additional
run target is `run_hipkittens_gemm_bf16fp32_cdna3_64x16`. On `gfx950`, the
additional run targets are `run_hipkittens_gemm_mxfp8_4wave`,
`run_hipkittens_gemm_fp8fp32_4wave`, and
`run_hipkittens_gemm_bf16fp32_16x32`. On `gfx1250`, the additional run target
is `run_hipkittens_gemm_bf16fp32_gfx1250_naive`. The runners compute CPU
references, validate GPU output, and then run short corpus-sized benchmarks
where the upstream runner includes benchmarking.
