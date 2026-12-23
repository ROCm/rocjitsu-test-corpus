# rocjitsu benchmarks

Workload sources live under `corpus/benchmarks/`, with a sequential runner in
`benchmarks/`. Suite TOML files contain case metadata and parameters. Benchmark
runs are separate from normal pytest collection.

## Setup and run

Use Python 3.12 and install the pinned GPU dependencies with
`python -m pip install -r benchmarks/requirements.txt`. For the concrete
rocjitsu build and launch recipe, see the
[rocm-systems benchmark guide](https://github.com/ROCm/rocm-systems/blob/develop/emulation/rocjitsu/docs/benchmark-suite.md).

The consumer supplies the launch command and one base config per selected target.
Set `HSA_ENABLE_SDMA_COPY_SIZE_OVERRIDE=0` for large host/device copies with the
pinned SDK:

```bash
export HSA_ENABLE_SDMA_COPY_SIZE_OVERRIDE=0
python -m benchmarks.runner \
  --rocjitsu-source-dir "$src" --build-dir "$build" \
  --target-config "gfx950=$gfx950_config" \
  --target-config "gfx1250=$gfx1250_config" \
  --thread-policy default --thread-policy single \
  --run-wrapper "\"$rocjitsu\" --config {config} --" \
  --output .benchmark-artifacts/run-001
```

`--run-wrapper` is a shell-style argument list, parsed without executing a shell.
It must contain exactly one standalone `{config}` token, which the runner
replaces with the generated per-cell config path before appending the workload
command. Quote paths containing spaces inside the wrapper string; shell
operators and variable expansion are not interpreted by the runner.

`--target-config TARGET=PATH` is repeatable. Relative paths resolve from the
invoking directory. Every selected target needs a mapping; extra mappings are
allowed for convenience when selecting a subset. The runner snapshots selected
configs before execution and derives each cell's config from that snapshot.
It removes the simulation tick limit and adds selected plugin/report paths.
Base configs must not enable plugins or sinks. Engine/dispatch/helper counts are
preserved, but the runner overrides `cpu_thread_budget` at launch: it passes
`--cpu-thread-budget 0` for `default` and `--cpu-thread-budget 1` for `single`,
to both native probes and workload commands. Zero selects automatic sizing even
when the input config contains a nonzero budget; it does not guarantee
multithreading. Independent budget flags in `--run-wrapper` are rejected.
Explicit engine/dispatch/helper config settings can exceed the budget; the native
`--thread-budget-table` probe must resolve exactly 1/1/0 (one total worker) for
`single` or setup fails.
Each selected target/policy is probed once. Under `<target>/<thread-policy>/`,
`config.json` retains the input budget, while `allocation.json` records the
resolved native probe allocation and **probe command**, not the timed workload
command; `policy.txt` retains the raw probe output. Per-cell `config.json` files
also retain the input budget. For example, an input `cpu_thread_budget` of 7 stays
7 in both saved configs, but the launch arguments select 0 for `default` or 1 for
`single`. The saved budget alone does not describe the effective allocation.
Policy is recorded on each raw result, not in the execution summary.

The runner checks the Release configuration, disabled LTO/sanitizers,
source root, and selected plugin binaries. SDK preflight requires
`rocm-sdk-devel` in the Python environment running `benchmarks.runner`. The
runner also uses this environment's Python interpreter to launch workloads. SDK
discovery and version recording happen in the runner process, independently of
rocjitsu's build toolchain and any cached `ROCM_PATH`. The wrapper must
select the binary from that build; arbitrary wrapper commands cannot be checked
against CMake metadata. Rebuild rocjitsu after source changes.

The default `benchmarks/suites/performance-v1.toml` contains 20 case definitions and
28 target/case combinations across `gfx950` and `gfx1250`:

- GPT-OSS windowed and full causal attention on both targets.
- Triton persistent and grouped GEMM on both targets.
- Triton FP32 softmax and layer normalization, each at 131072 × 2048.
- DeepSeek FP8 MLP projections with target-specific token counts.
- DeepSeek activation quantization (BF16 to FP8) and weight dequantization
  (FP8 to FP32), each at 32768 × 8192.
- TensileLite BF16 Stream-K and MXFP8 on gfx950, and BF16 subtile and MXFP4
  Stream-K on gfx1250.

Four larger gfx1250 cases come from
[rocm-systems issue 12611](https://github.com/ROCm/rocm-systems/issues/12611):
DeepSeek W1 and W2 with 3072 tokens, four grouped 3584³ GEMMs, and persistent
8192 × 8192 × 4096 matmul. Their `configuration = "large_tile"` selects the issue's
fixed launch settings: Triton tiles 128 × 128 × 64 with four warps and two stages;
DeepSeek tiles 64 × 64 × 128 with eight warps, three stages, and unit base scales.
The scale tensors also vary by row, column block, and reduction block for validation.
This manifest defaults to zero warmups and one sample after compile-only preparation,
with rocjitsu's default CPU thread budget and the caller's CPU affinity.

Seven of these definitions also support `single`, selecting five cases per
target (10 target/case combinations):
full causal attention, persistent matmul, grouped GEMM, the smaller DeepSeek W1
projection, and BF16 TensileLite. All shapes and kernel settings match their
default-threaded counterparts. This keeps all four libraries while excluding
the large issue 12611 cases, windowed attention, W2 projections, MX variants,
softmax, layer normalization, and activation/weight conversions.
The issue's later measurements put the large W1/W2 cases near 14 minutes per
single-threaded launch; those cases remain in the default suite only.
End-to-end runtime includes setup, compilation, output reset, and CPU validation;
it is longer than the sum of measured kernel durations.

Without filters, the runner selects all TOML-supported case/target/policy
combinations: 38 for this suite, in one invocation and one `run.json`. Explicit
`--case`, `--target`, and `--thread-policy` filters narrow that supported set;
they never add unsupported combinations. Use `--thread-policy default` for only
default-worker cases or `--thread-policy single` for only supported single-worker
cases. Repeat `--thread-policy` to select both policies:
`--thread-policy default --thread-policy single`. Either flag order is equivalent
to omitting the policy filter; execution order remains `default` then `single`.
Each occurrence accepts only `default` or `single`; comma-separated values,
unknown values and repeated copies of the same policy are rejected.
Cases are not duplicated in TOML.

Use `--manifest benchmarks/suites/smoke.toml` for a short
suite, repeated `--case` and `--target` flags for subsets, and
`--warmups`/`--samples` for experiments. Omitted sampling flags use the selected
manifest's recipe: performance-v1 0 warmups/1 sample, smoke 1/3, and
plugin-overhead 3/21. Each flag overrides only its corresponding setting;
for example, smoke with `--warmups 0` uses 0 warmups and 3 samples.
Warmups must be nonnegative integers, and samples must be positive odd integers.
There is no arbitrary upper sampling cap. Native llama, full Tensile and
TensileLite adapters require each count to fit a native `int` (2147483647 on
supported builds); shape and allocation bounds remain separate and unchanged.
Standalone workload adapters also accept even sample counts. Large counts still
consume time and timing-output memory and remain subject to the run timeout.
Invalid manifest recipes are rejected even when CLI overrides are supplied.
Each invocation accepts
one manifest; repeated `--manifest` flags are rejected, including identical paths.
Each file retains its scalar timeout: performance-v1 1200 seconds,
plugin-overhead 300 seconds, and smoke 60 seconds. Sample counts must
be positive and odd. `--list` shows case, target and policy columns
without building or requiring GPU dependencies. Output directories must be new.
Target/policy groups run sequentially, as do cases within each group. Failures
and timeouts leave finalized partial results;
the runner returns failure if any selected cell fails.
Invalid base configurations are rejected before creating the output directory.
If a native policy probe or setup fails before the initial `run.json` checkpoint,
the runner removes its new output directory so the same path can be retried.
After that checkpoint, failures preserve partial results as usual.

## RDNA-expanded performance-v2

`benchmarks/suites/performance-v2.toml` preserves performance-v1's CDNA definitions
and selections and adds 28 measurement cells across gfx1100/gfx1201. Select it
explicitly with `--manifest`; the runner's default remains performance-v1.
Shared grouped/persistent GEMM IDs retain both CDNA policies and use per-target
`thread_policy_overrides` to enable only `default` on RDNA.

The RDNA selection adds checked FP32 softmax/layer normalization at 65536 x 2048;
Gluon 1D copy (`single`) and 2D strided copy (`default`); four full-Tensile FP32
mechanisms (`default`); and bounded llama RoPE/gather (`default`) and Q4_0 matvec
(`default` and `single`). These are host simulator measurements, not native GPU
performance. Full-Tensile FP16 WMMA is not included.

Install the same pinned benchmark requirements, including both RDNA device
packages, and supply the additional target configs. Prepare the provider-specific
artifacts outside timing before invoking the suite:

- [Gluon copies](../corpus/benchmarks/gluon/README.md): pinned unchanged kernels,
  provenance verification and stride-safe full-output checks.
- [Full Tensile](../corpus/benchmarks/full_tensile/README.md): separate source pin,
  generated libraries and native adapter; set `FULL_TENSILE_ARTIFACTS` and
  `FULL_TENSILE_RUNNER`. Split-K timing includes helper and main launches.
- [llama/GGML operators](../corpus/benchmarks/llama/README.md): separate source pin,
  out-of-source HIP build of `runner.cpp` as `llama_bounded_ops`, selected through
  `ROCJITSU_LLAMA_BINARY`; launch rejects missing/stale adapter-source receipt hashes
  with an explicit rebuild instruction (no automatic build). Timing encloses a fixed
  graph invocation, including internal activation packing, not an adaptive loop.

Keep performance-v1's cells unchanged for historical reproduction. The expanded recipe
has a distinct benchmark-set identity; it does not change the raw-run schema.
Publishing a filtered local qualification run as the complete recipe is invalid.

## Race-detector performance-v3

`benchmarks/suites/performance-v3.toml` extends performance-v2 with four copies
of existing fast `default`-policy cells that run with the race plugin, one each
for TensileLite on gfx950 and gfx1250, Triton on gfx1250, and full Tensile on
gfx1201. A case opts in with `plugin_profile = "race"`, so each plugin cell is
an ordinary case with its own ID and the `Race Detector` suite. Any cell whose
effective profile is not `"none"` carries `"plugin_profile"` in `run.json`,
letting reports keep plugin timings out of plain emulator totals.
`--plugin-profile` applies a profile to every selected cell and is rejected only
when a selected case declares a non-`"none"` `plugin_profile`.

## Measurement and dependencies

TensileLite cases require `TENSILE_CANDIDATE_ARTIFACTS` to point to generated
artifacts and `TENSILE_CANDIDATE_RUNNER` to point to the native executable. Follow
[the build and generation instructions](../corpus/benchmarks/tensile_candidates/README.md)
before running the performance suite. The persistent and grouped Triton kernels
and DeepSeek kernel are vendored in the corpus.

Triton workloads write `workload.progress.json` beside their result, recording
preparation, compilation, warmup, sample, and validation stages. Compilation
compiles and loads kernels without executing them; progress writes stay outside
the measured interval.

Each sample measures host elapsed time around launch and device synchronization.
Input allocation, descriptors, and result serialization stay outside samples.
Kernels are compiled and launch handles initialized before sampling, without
executing an implicit initialization launch. Requested warmups run before the
samples; with zero warmups, the first execution is the first timed sample.
Remaining first-execution runtime costs can still occur in that sample.

Each Triton sample launches one benchmark kernel. The DeepSeek, grouped
GEMM, and persistent GEMM adapters poison outputs before each warmup and sample.
GPT-OSS attention, `triton_softmax`, `triton_layernorm`, and the
activation/weight conversions do this too. Reset and synchronization complete
before the sample timer starts.
Validation checks the final sampled output and never launches the benchmark
kernel again. Zero warmups and one sample therefore executes each benchmark
kernel exactly once. With multiple samples, only the final sample is checked;
the output reset prevents values from earlier launches hiding missing writes.

The candidate GEMM adapters use positive dyadic factors varying by row, column,
group, reduction block, and within each 64-element K tile. Both operands vary
independently between reduction blocks. DeepSeek scales vary across both free
and reduction axes. The scheduled shapes accumulate exactly in FP32, so the
checker compares the rounded output without a blanket tolerance. For FP16
reductions above 32,768, power-of-two free-axis factors preserve accumulation
headroom and keep outputs finite. These patterns exercise representative indexing
and scale errors, not all possible permutations. Nonfinite values and failed
references fail the case. The Tensile adapter validates every measured launch;
see its [README](../corpus/benchmarks/tensile_candidates/README.md).

GPT-OSS uses fixed-seed BF16 inputs varying across all axes, with positive value
inputs and varying queries, keys, and sinks. It checks the final sampled output
with the upstream CPU reference using explicit BF16 bounds (`rtol=0.016`,
`atol=1e-5`). Reference chunks contain one batch, one KV head, and at most 128
query positions, retaining all keys and absolute query offsets for causal/window
masking. Each temporary FP32 attention matrix is at most 12 MiB for the largest
performance-v1 shape; full input and output storage still scales with the problem.

The extracted GPT-OSS attention implementation lives in
`corpus/benchmarks/third_party/gpt_oss/attention.py`. Its `NOTICE.md`
records the upstream revision and extracted functions; `LICENSE` contains the
upstream license. The launch adapter stays in `triton/workloads.py` and calls
`_attn_fwd` directly with fixed launch settings; it does not download a model or autotune.

Package versions are pinned in `requirements.txt`; generated kernels and caches
are build artifacts.

## Defining cases

Each suite is a TOML file. For workloads with bounded parameters,
add a case using an existing workload to try another accepted size or dtype;
no Python change is needed, but acceptance alone does not qualify the new case.
Full Tensile is the fixed-selection exception described below:

```toml
[[cases]]
id = "triton.copy_fp32_32m"
workload = "copy"
suite = "Triton"
name = "32 MiB contiguous FP32 copy"
operation = "Copy"
targets = ["gfx950", "gfx1250"]
thread_policies = ["default"]
plugin_profile = "none"
params = { dtype = "fp32", elements = 8388608 }
```

`workload` selects the preparation function; `id` identifies the case in
`--case` selection and dashboard history. Give different parameter variants
distinct IDs, even when their display names match (for example,
`deepseek.mlp_w1_m64` and `deepseek.mlp_w1_m256`). The bundled suites use the same
workload ID across thread policies, without a `.default` or `.single` suffix.
Threading is execution policy, recorded separately as each result's
`thread_policy`, not a workload change. Result identity is `(id, target, thread_policy)`.
`operation` describes the overall computation, including composite operations;
it is metadata, not identity. The runner carries
the explicit manifest ID unchanged into selection, raw results, and case output
paths; it does not derive IDs from display names or strip suffixes at runtime.
Each file has required `name`, `warmups`, `samples`, `timeout_seconds` and cases;
every case explicitly
declares nonempty `targets` and `thread_policies`, and a `plugin_profile`
(`"none"` for a plain emulator run). An optional `extends` names another
manifest in the same directory; its cases, including those it extends, come
first and unchanged, followed by this file's cases. Extending only adds cases;
sampling and timeout come from this file. There are no file-level
target/threading fields and no per-case sampling recipes.

An optional per-case `thread_policy_overrides` table replaces `thread_policies`
for named targets only; unlisted targets retain the default list. For example:

```toml
targets = ["gfx950", "gfx1250"]
thread_policies = ["default", "single"]
thread_policy_overrides = { gfx1250 = ["single"] }
```

This case supports both policies on gfx950 and only `single` on gfx1250.
Overrides replace rather than intersect or extend the default list: a target
override may also select `single` when `thread_policies = ["default"]`.
Both `targets` and `thread_policies` remain required nonempty, duplicate-free
lists. Override keys must be declared case targets, and each override value must
be a nonempty, duplicate-free list containing only `default` and/or `single`.
Omitting the table or supplying `{}` leaves support unchanged. Invalid overrides
are rejected before listing cells or creating run output. CLI filters only narrow
this effective support; execution still groups targets in manifest order and
policies as `default`, then `single`, regardless of override list order.

Dimensions, dtypes, and operation parameters belong in TOML; launch settings
such as tile sizes, warps, and stages stay in code and are recorded in results.
To add a new operation, add its preparation and parameter validation, register
its name with the runner, and define a case in a suite. Prefer existing upstream kernels and small
launch adapters.

Supported parameters (all dimensions are positive integers):

| Workload | Parameters besides `dtype` | Dtypes |
|---|---|---|
| `copy`, `vector_add` | `elements` | fp16, bf16, fp32 |
| `transpose`, `softmax` | `rows`, `columns` | fp16, bf16, fp32 |
| `gather` | `source_elements`, `output_elements`, `index_stride`, `index_offset` | fp16, bf16, fp32 |
| `atomic_add` | `elements`, `buckets` | fp32 |
| `rmsnorm` | `rows`, `columns`, `epsilon` | fp16, bf16, fp32 |
| `gemm` | `m`, `n`, `k` | fp16, bf16 |
| `gpt_oss_attention` | `batch`, `query_heads`, `key_value_heads`, `sequence`, `window`, `head_dimension` | bf16 |
| `triton_persistent` | `rows`, `columns`, `reduction`; optional `configuration = "large_tile"` | fp16 |
| `triton_grouped` | `rows`, `columns`, `reduction`, `groups`; optional `configuration = "large_tile"` | fp16 |
| `triton_softmax` | `rows`, `columns` | fp32 |
| `triton_layernorm` | `rows`, `columns`, `epsilon` | fp32 |
| `deepseek_act_quant` | `rows`, `columns` | bf16 |
| `deepseek_weight_dequant` | `rows`, `columns` | fp8 |
| `tensile_candidate` | `variant`, `m`, `n`, `k`; explicit matching case `targets` | bf16, mxfp8, mxfp4 (matching variant) |
| `deepseek_fp8` | `rows`, `columns`, `reduction`; optional `configuration = "large_tile"` | fp8 |
| `gluon_copy` | `elements` in 1..134217728; [Gluon guide](../corpus/benchmarks/gluon/README.md) | fp32 |
| `gluon_copy_2d` | `rows`, `columns` in 1..134217728; product <=134217728; [Gluon guide](../corpus/benchmarks/gluon/README.md) | fp32 |
| `llama_rope` | `k`, `heads`, `tokens` in 1..32768; `k` even; footprint bounds below; [llama guide](../corpus/benchmarks/llama/README.md) | fp32 |
| `llama_matvec` | `k`, `rows` in 1..32768; `k` divisible by 32; `tokens=1`; footprint bounds below; [llama guide](../corpus/benchmarks/llama/README.md) | fp32 |
| `llama_gather` | `k`, `rows`, `tokens` in 1..32768; `k` divisible by 32; footprint bounds below; [llama guide](../corpus/benchmarks/llama/README.md) | fp32 |
| `full_tensile` | Exactly four fixed parameter dictionaries (`valu`, `tensor`, `splitk`, `pointer`); [full-Tensile guide](../corpus/benchmarks/full_tensile/README.md#fixed-scope-and-parameters) | fp32 |

Gluon and llama support gfx1100/gfx1201. Gluon/llama `dtype` defaults to `fp32`
for standalone callers and no other dtype is accepted. The llama footprint
limits are `k * heads * tokens <= 134217728` for RoPE and
`k * rows <= 134217728` for matvec/gather; all three additionally require
`k * tokens <= 134217728`.

Full Tensile requires the entire parameter dictionary, including `variant`,
`dtype`, dimensions and scalars, to match one of the four entries in
[`prepare.py:CASES`](../corpus/benchmarks/full_tensile/prepare.py).
The provider guide above lists their exact values. Editing a full-Tensile shape in TOML alone is not supported;
changed shapes, missing keys, extra keys and different dtypes fail before generation.

Input acceptance is not qualification. These bounds describe adapter validation,
not an arbitrarily qualified numerical domain. The finite selected cases and
execution policies live in the suite TOML; smaller or alternate accepted inputs
can support integration tests but do not become qualified benchmark cases merely
by passing the parameter validator.

The legacy `softmax` and `rmsnorm` workloads use local kernels and do not
validate their outputs. The performance-v1 `triton_softmax` and `triton_layernorm`
workloads use pinned upstream kernels, varied inputs, output poisoning, and
full-output CPU checks. RMSNorm and layer normalization are different operations:
RMSNorm scales by the root mean square without subtracting the mean; layer
normalization subtracts the mean and scales by the standard deviation.

For Tensile variants, target restrictions, native build instructions, and
`TENSILE_CANDIDATE_ARTIFACTS` / `TENSILE_CANDIDATE_RUNNER`, see the
[Tensile candidate guide](../corpus/benchmarks/tensile_candidates/README.md).

Gather accepts a nonnegative index offset and wraps indices by source size.
RMSNorm epsilon must be finite and positive. GEMM uses non-transposed inputs,
matching input/output dtypes, and FP32 accumulation. GPT-OSS requires head
dimension 64, sequence lengths divisible by 64, query heads divisible by KV
heads, and a window of zero (full causal attention) or a positive multiple of 64.
Unsupported parameters fail the case before GPU allocation.
Grouped GEMM requires full tiles: rows and columns divisible by 64 by default,
or 128 with `configuration = "large_tile"`, and reduction divisible by 64.
The upstream `triton_softmax` and `triton_layernorm` adapters support up to
16384 columns. Both use eight warps and one program per row; softmax uses two
stages and layer normalization uses one. Layer normalization requires a finite,
positive epsilon. Activation quantization requires columns divisible by 128 and
uses 128-element blocks. Weight dequantization uses 128 × 128 tiles, including
masked edge tiles. Both DeepSeek conversions use four warps.

These four default-thread workloads poison outputs before every launch
and check every output of the final sample in CPU chunks. Layer normalization also checks
its mean and reciprocal standard deviation; activation quantization checks its
block scales. The chosen dyadic conversion inputs allow exact output checks.
The reductions use FP64 CPU references with FP32 error bounds. Validation does
not launch these benchmark kernels again.

## Results and plugins

`run.json` follows the [raw run schema](raw-run-schema.md): corpus-owned
`schema_version` (currently 1), `publication`, `execution_summary`, flat
`benchmark_results`, and `provenance`. Raw timing samples are in seconds.
Publication metadata is present from the initial checkpoint. Corpus leaves all
publication fields null, including every `publication.source` field,
`publication.workflow_commit_sha` and `publication.tensile_commit_sha`. The
workflow fills them later; corpus still records the measured rocjitsu commit
SHA and commit timestamp in raw provenance. No external test catalog is required.
The existing dashboard/publisher is not migrated or verified by this corpus-only
change; see the schema for the publication metadata contract.
The schema records cell status, operation, policy, problem parameters,
package versions, and both rocjitsu and corpus revisions and commit timestamps.
Each cell retains `workload.json`,
`stdout.txt`, `stderr.txt`, and its generated `config.json` under
`<target>/<thread-policy>/cases/<case-id>/`. No target config hashes are emitted.
The group contains `config.json`, `policy.txt`, `stderr.txt` and `allocation.json`.
Problem definitions come from TOML parameters for both successful and failed
cases. Derived launch and source metadata remain in `workload.json`.
A workload that fails early may have no `workload.json`.

On SIGINT or SIGTERM, the runner terminates the active workload, saves captured
stdout and stderr, retains existing workload and plugin artifacts, and
finalizes `run.json` with a finish time and failed status for unfinished cells.
Completed cells retain their results; cells that have not started have no artifacts.

Use `--manifest benchmarks/suites/plugin-overhead.toml` (3 warmups and 21 samples) and
`--plugin-profile none|logging|race|throughput`, running each profile into a
separate output directory. Each enabled profile must produce its report.
The race profile sets `wait_checking` to `on` in its generated configuration,
enabling ordinary checks and disabling XCNT replay-source checks.
Reports cover the entire process, including setup and warmups; timing samples
retain the same boundary across profiles.

## Harness tests

Run the benchmark harness tests through the repository's pytest configuration,
without ROCm dependencies. pytest-xdist supplies the plugin used by the root
configuration; install these test tools separately from the AMD package index:

```bash
python3 -m pip install --index-url https://pypi.org/simple \
  'pytest>=5.4.1' 'pytest-xdist>=1.32.0'
python3 -m pytest -q tests/test_benchmark_*.py tests/test_measurement_progress.py
```
