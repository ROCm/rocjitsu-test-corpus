# rocjitsu Test Corpus

This repository vendors third-party resources and adapts them into test cases
for rocjitsu regression coverage. The main pytest entrypoint is `tests/test_corpus.py`.

## Repository Layout

```text
corpus/
  iree/       IREE run-module cases and target configs.
  kernels/    HIP kernel reproducers, CMake runners, and vendored sources.
  cts/        HIP semantic tests organized by target family.
  dbt/        Offline DBT translation profiles.
  semantics/  Standalone target-specific HIP semantic programs.
  llama/      llama.cpp test-backend-ops cases and vendored GGML sources.
  vulkan/     Pinned Vulkan compute and texel-buffer CTS selections.
  system-cts/  VFIO, peer fabric and multi-node RCCL qualification.
  runtime-cts/ Direct-KFD aql/ and capability-gated pm4/ suites.
  runtime/    HIP runtime integration, including the file-limit matrix.
  race/       Race-detector integration programs and standalone mutation kernels.
  tensile/    gfx1250 TensileLite configs and generated artifacts.
  race/       Race-detection kernels and their pinned per-target assembly.
  benchmarks/ Parameterized Triton benchmarks and reused upstream kernels.

tests/
  test_corpus.py       Unified pytest entrypoint.
  test_suites/         Suite adapters used by test_corpus.py.
  support/             Shared discovery, target, build, and run helpers.

scripts/
  build_vulkan_cts.sh
  run_gfx1250_regression.sh
  extract_gfx1250_hsacos.py
  ... additional corpus helper scripts

benchmarks/            Sequential runner and benchmark suites.
requirements.txt       Python packages for pytest and corpus helpers.
```

## Benchmarks

The [benchmark guide](benchmarks/README.md) covers installation, sequential
execution, upstream kernel reuse, and results. Benchmark sources follow the
corpus provider layout; execution is separate from pytest regression tests.
CI orchestration and simulator configurations remain in rocm-systems.
The guide's [supported-parameter table](benchmarks/README.md#defining-cases)
includes the RDNA Gluon, llama/GGML and full-Tensile workloads. Gluon and llama
accept bounded inputs; full Tensile requires one of four fixed parameter
selections. Accepted inputs do not by themselves establish case qualification.

## Corpus Contents

- `corpus/iree/`: IREE HIP e2e and matmul cases described by JSON files. The
  suite compiles with `iree-compile` and runs with `iree-run-module`.
- `corpus/kernels/`: standalone GPU kernels, including [Guitar Hero](corpus/kernels/cases/guitar-hero/README.md)
  assembly tests for integer, floating-point, and memory instructions. Other
  backends include `hip-stream-k`, `hip-matmul`, `hipkittens`, and `rocblas`.
- `corpus/cts/`: HIP semantic tests organized by target family, including
  FPSan-derived floating-point cases and standalone integer ISA cases. The
  gfx1250 integer suite covers the portable RDNA4 integer families, both
  gfx1250 integer matrix forms, and selected gfx1250-specific instructions. Its
  build-time coverage gate extracts the gfx1250 image from each linked test
  executable and verifies that every expected opcode is present in the code
  that the runtime test executes.
- `corpus/vulkan/`: pinned Vulkan CTS compute, texel-buffer, and storage-image
  cases for RDNA1, RDNA2, RDNA3, RDNA3.5, and RDNA4 through Mesa RADV. See the
  [build and local smoke-test guide](corpus/vulkan/README.md).
- The [system CTS](corpus/system-cts/README.md) qualifies the gfx1250 VFIO transport,
  QEMU guest peer coherence, and RCCL scale-up and scale-out. Select `--case four-node`
  for the four-node, two-MI455X-per-node topology in daemon and guest modes.
- `corpus/runtime-cts/`: standalone direct-KFD queue, packet, dependency,
  SDMA and shader stress tests with gfx9, gfx11 and gfx12 support. Run binaries directly or
  through the manifest-based pytest adapter (`--suite aql` or `--suite pm4`); see the [build instructions](corpus/runtime-cts/README.md).
- `corpus/semantics/`: standalone HIP programs with deterministic inputs,
  source-ISA coverage, and typed results that can be captured under any
  externally selected launch configuration.
- `corpus/llama/`: selected `llama.cpp` `test-backend-ops` cases with the pinned
  GGML sources they were measured against. See `corpus/llama/README.md`.
- `corpus/tensile/`: gfx1250 TensileLite YAML configs, manifests, numeric smoke
  lists, and generated HSACO/code-object artifacts. This corpus is run by the
  Tensile scripts, not by `tests/test_corpus.py`.
- `corpus/race/`: small HIP kernels for scoring race and data-hazard detectors,
  with their device assembly pinned per gfx target and an inventory in
  `cases.toml`. See the [regeneration and check workflow](corpus/race/README.md).

`tests/test_corpus.py` discovers and runs the `iree`, `kernels`, `cts`, `dbt`,
`semantics`, `llama`, `vulkan`, `race`, `aql`, and `pm4` suites. By default it
uses target `gfx1201` and selects the first three; the other suites are opt-in.

### rocjitsu race-detector integration

`corpus/race/integration/` owns the gfx942, gfx950, gfx1151 and gfx1250 GoogleTest programs,
their shared fixture, race-log matcher, CMake build, and case-list configs.
The opt-in `--suite race` adapter builds these integration programs with the
corpus HIP toolchain and runs each GoogleTest case separately. It covers this
integration collection only. `corpus/race/kernels/` contains the separate
standalone kernels used for baseline/mutant comparisons by the mutation tooling;
they are not collected by this pytest adapter. Assembly snapshots, inventory,
and regeneration scripts for that collection also belong under `corpus/race/`.

The caller supplies a plugin-free base simulator config through
`ROCJITSU_RACE_CONFIG` and a run wrapper containing one standalone `{config}`
token. The suite derives a private race-plugin config and report directory for
every case. Run execution separately from other suites, whose wrappers use a
fixed configuration rather than per-case substitution. Collection with
`--collect-only` and build-only use with `--skip-all-runs` do not require a
launcher or base simulator config and may select multiple suites.

The base config must match `--target`. For gfx950 use
`emulation/rocjitsu/tests/race-detector/race_test_config.json` from rocm-systems:
its 1-XCD/4-CU topology avoids the memory cost of a full MI350X simulation for
each parallel test. For gfx1151 use `emulation/rocjitsu/configs/gfx1151_8060s.json`,
and for gfx1250 use `emulation/rocjitsu/configs/gfx1250_mi455x.json`.
For gfx942 use
`emulation/rocjitsu/tests/race-detector/race_test_gfx942_config.json`, supplied
by the [systems companion](https://github.com/ROCm/rocm-systems/pull/12583).
It also uses a 1-XCD/4-CU topology and is used for gfx942 race qualification.

The `rocjitsu` on `PATH` must include the race plugin changes from
[rocm-systems#15689](https://github.com/ROCm/rocm-systems/pull/15689) and
[rocm-systems#17461](https://github.com/ROCm/rocm-systems/pull/17461).
Builds without the first report only the first read in
`VmemRaceTest.no_wait_race`, even with `wait_checking=on`. Builds without the
second detect the race in cases such as `neighbour_slot_write_in_flight_race`,
on every target, and still fail them, because the report lacks the line that
names the barrier. With `ROCM_SYSTEMS` pointing to the matching checkout,
run the gfx950 suite with

```bash
ROCM_PATH=/path/to/rocm-sdk \
ROCJITSU_RACE_CONFIG="$ROCM_SYSTEMS/emulation/rocjitsu/tests/race-detector/race_test_config.json" \
pytest tests/test_corpus.py \
  --target gfx950 \
  --suite race \
  --run-wrapper "rocjitsu --config {config} --"
```

Set `ROCJITSU_RACE_BUILD_ROOT` to keep the CMake build outside the checkout.
Returning-atomic tests cover compiler-generated and explicit VM-only waits,
with no-wait and EXP-only controls. FLAT-to-LDS exchanges check both a
synchronized barrier and a missing-barrier control on gfx942, gfx950 and gfx1151. The
gfx950 suite also keeps full-wave and lane-zero atomic controls separate.
The ordering pair issues a returning GLOBAL atomic followed by a GLOBAL load
into the same VGPR, without an intervening wait; a final `vmcnt(0)` precedes
checking the loaded value. Replacing that load with a VALU overwrite must report
a VGPR write race. These cases distinguish same-class writeback ordering from
result readiness. Numerical checks verify atomic side effects in every atomic
case and final output values in the safe variants. Raced VGPR values are
unconstrained; untouched masked lanes retain their exact-value checks.
Select the ordering pair with
`--case RaceTest.vmem_gfx942_atomic_global_same_vgpr` and
`--case RaceTest.vmem_gfx942_atomic_valu_overwrite_race`, substituting gfx950 or
gfx1151 to test those targets.

The gfx1250 program covers tensor DMA (`tensor_load_to_lds`,
`tensor_store_from_lds`). Each race case is a synchronized case with one step
removed or changed: the issuing wave's `s_wait_tensorcnt`, another wave's
barrier, the DS or async-load wait before a store, the TENSORcnt wait between
overlapping tensor transfers from one wave, or one transfer from a partial
wait. Further cases check that an iterated tensor instruction, a NULL tensor,
a NOP tile, an empty gather and a store outside the tensor each occupy one
TENSORcnt slot (for a NULL tensor, a rocjitsu assumption pending hardware
validation); that zero-filled elements are tracked while padding and a store's
out-of-tensor elements are not; and that a tile extending past the LDS
allocation transfers its in-range part. The program also covers async copies
(`global_load_async_to_lds_b32`, `global_store_async_from_lds_b32` and `_b128`),
whose race cases remove or change the `s_wait_asynccnt` before an LDS access,
another wave's barrier, the DS wait before a store, or the wait between an
async copy and a tensor transfer, or replace `s_wait_asynccnt` with
`s_wait_storecnt`. Partial waits check that loads complete in order with loads
and stores with stores, but loads and stores out of order with each other.
Further cases check a store's B8 and B128 extents, IOFFSET, partially active
EXEC, lanes past the LDS allocation (a B128 lane straddling its end reads its
in-range bytes), that a store with EXEC zero still occupies an ASYNCcnt slot,
an async store of another wave's async-load tile, that readers of one tile need
no wait between them, a double-buffered store loop, and compiler-generated
copies from the async builtins. The compiler emits no `s_wait_asynccnt` for
those builtins, not even before `__syncthreads()`, so their race cases check
current compiler behavior and must be updated if the compiler adds the waits.
The program also covers the split workgroup barrier (`s_barrier_signal`,
`s_barrier_wait`): a barrier orders what a wave completed before its own
signal, for waves past their own wait. Race cases move the wait for a DS
access, a tensor transfer or an async copy to after the wave's signal, issue a
write after the signal, read before the reader's own wait, or have a wave
signal and then end. Clean cases check that a wave may work on LDS no other
wave touches between its signal and its wait, that an access completed after
one signal is ordered by the wave's next, that a wave may end instead of
signalling, and a double-buffered loop of eight barrier rounds.
The signal-then-end case is a detector regression for a sequence the CDNA5 ISA
explicitly discourages because it can leave the barrier unusable.
The LDS barrier-cell cases synchronize waves through a 64-bit LDS cell rather
than `s_barrier`: a producer arrives with `ds_atomic_barrier_arrive_rtn_b64`,
`ds_atomic_async_barrier_arrive_b64` or a tensor descriptor's completion
arrival, and a consumer polls the cell's phase before it touches the data.
Their race cases drop the consumer's poll, move a transfer to after its
arrival, pair an arrive with a transfer it is not ordered after (a DS arrive
with a pending tensor load, an async arrive with a pending async store),
arrive at a cell whose initialization no barrier ordered, or have a wave rely
on an `s_barrier` after the arrival for a transfer its producer never waited
for. Further cases use the cell as a non-blocking workgroup barrier and run a
double-buffered pipeline with no `s_barrier` in its loop. The cases poll bit 29 of the cell, the low
phase bit at the pending-count width RocJITsu models.
When the conflicting access of an LDS race was in flight as its wave signalled
a barrier, and the accessing wave is ordered after that signal (it passed the
barrier, or synchronized with a wave that did), the report names that wave,
the barrier and the counter to wait for before it. `RaceExpectation` can require
that line (`barrier`, the barrier instruction, matched whole; `barrier_wave`;
`barrier_wait`) or that no report has it (`no_barrier`). The barrier program,
built for every target, covers a write and a load left in flight at a barrier
and then touched by the other wave, with their waited partners; a write left
in flight that only its own wave reads back, which is not a race and is not
reported; and a race with no barrier at all, which names none. The gfx1250
program adds a named barrier, a FLAT store to LDS, a cluster barrier whose
reader does and does not wait on it, and a writer that runs a barrier ahead of
its reader, and its split-barrier, tensor and async race cases check the line
too; the gfx950 program adds a direct-to-LDS load in flight at `s_barrier`.
The gfx1250 program does not build the shared VMEM cases, which use pre-GFX12
waits.

Before entering each private case directory, the adapter resolves relative
launcher paths and plain arguments naming existing files against the corpus
checkout. This includes interpreter scripts such as `python3 ./wrapper.py`,
regardless of executable permission. Options (`--key=value`), environment
assignments (`KEY=value`), directories, and nonexistent paths are passed through;
relative paths in those arguments refer to the private case directory. Use
absolute paths for those operands when they must refer elsewhere.
Parallel workers share one successful build and matcher result per target for
the current pytest invocation; a new
invocation reruns the incremental build. Set `CMAKE_BUILD_PARALLEL_LEVEL` to
control compiler concurrency (otherwise the pytest worker count is used).
The HIP programs retain their functional and race-report assertions and reject
allocation, copy, launch, and synchronization errors, including in deliberately
racy tests. The same build runs the host-only race-log parser and matcher
tests, plus GPU-free fixture tests that inject HIP failures.
Each invocation records a GoogleTest XML report and requires the selected case
to complete successfully; empty selections and skipped cases fail the corpus test.
The race log must also contain a test-kernel dispatch; a runtime copy dispatch
alone cannot establish that the integration kernel executed.
Each case retains the original 30-second execution timeout by default. Set
`ROCJITSU_RACE_CASE_TIMEOUT=<seconds>` to choose a different deadline, for
example when a retrying run wrapper has a longer overall limit. The value must
be a positive, finite number of seconds and is validated before building
execution cases. The adapter stops the launched process tree on expiry and
reports the case's `run.log`, including
captured output. This includes nested sessions created by CI supervisors.
Wrappers must remain alive while supervising those sessions, so their children
stay discoverable through Linux procfs. Configure and build are not subject to
this case timeout.

For a direct run of a built HIP program, use a fresh working directory for each
GoogleTest case. The plugin writes to `sinks.dir` in its simulator config;
`RJ_SINK_DIR` does not configure the plugin. The matcher requires `RJ_SINK_DIR`
to equal the absolute `plugins` directory under the current working directory
and reads `./plugins/race.log`. Both paths must therefore name that directory.
For example, after building the gfx950 program (with `ROCM_SYSTEMS` and
`ROCJITSU_RACE_BUILD_ROOT` set to absolute paths):

```bash
race_case_dir=$(mktemp -d)
mkdir "$race_case_dir/plugins"
jq --arg sink "$race_case_dir/plugins" \
  '. + {require_all_plugins: true, plugins: {race: {}}, sinks: {types: ["file"], dir: $sink}}' \
  "$ROCM_SYSTEMS/emulation/rocjitsu/tests/race-detector/race_test_config.json" \
  > "$race_case_dir/config.json"
(
  cd "$race_case_dir"
  RJ_SINK_DIR="$PWD/plugins" ROCJITSU_RUNTIME_DIR=runtime \
    rocjitsu --config "$PWD/config.json" -- \
    "$ROCJITSU_RACE_BUILD_ROOT/gfx950/build/hip_race_tests_gfx950" \
    --gtest_filter=Gfx950RaceTest.global_to_lds_buffer
)
```

The pytest adapter sets up this contract and verifies GoogleTest completion and
test-kernel dispatch automatically; the direct command is useful for debugging
one case. The same layout applies to gfx1151 and gfx1250 with their matching
configs and binaries.

The target configs in `corpus/race/integration/configs/` accept `skip_compile_tests` to omit
cases from discovery and `skip_run_tests` to build without launching those cases.
Both lists use bare case names such as `vgpr_waitcnt`. The HIP program is shared
by all cases for an architecture, so discovery exclusions do not remove test
bodies from that program's compilation.

The optional `lds_waw_tests` list enables `plugins.race.lds_waw` only for the
named cases. The gfx950 WAW tests cover unordered writes of different values
and identical values, plus a barrier-ordered control. The identical-value
report is a documented false positive pending value-aware filtering.

CI orchestration remains in rocm-systems. Its
`.github/workflows/rocjitsu-corpus-tests.yml` runs this suite in the Release
lane and selects the corpus revision through both the `corpus_ref` dispatch
default and `ROCJITSU_DBT_CORPUS_REF`. Changes here reach that CI only after
both pins move to a merged corpus revision that contains them; update the two
pins together and validate the corpus/emulator pair in CI.

### gfx1250 memory CTS

The gfx1250-only memory CTS contains selected deterministic representatives for
scalar, S_BUFFER, global/FLAT, buffer, scratch, LDS, atomic, block,
asynchronous, transpose, and tensor-memory behavior. Its buffer coverage
executes stride-scale, swizzle-enable, and OOB-select descriptor modes with
host-side address and bounds oracles. Run an individual case through the normal
CTS entrypoint and an appropriate gfx1250 runtime or simulator wrapper:

```bash
rocjitsu --config /path/to/gfx1250.json -- \
  pytest tests/test_corpus.py \
  --target gfx1250 \
  --suite cts \
  --case memory_isa_gfx1250_tensor_test \
  --timeout 30
```

The default CMake build for `corpus/cts` runs
`memory_isa_gfx1250_source_coverage_test`. That gate extracts the linked
gfx1250 offload image with the selected SDK `llvm-objdump` and verifies the
manifest's required opcodes and material modifiers. It establishes instruction
presence, not functional correctness; the runtime GTests provide the semantic
oracles. After configuring a CTS build directly, build the linked-image gates
and run the complete memory collection with:

```bash
cmake --build <cts-build-directory>
rocjitsu --config /path/to/gfx1250.json -- \
  ctest --test-dir <cts-build-directory> \
    --output-on-failure \
    -R '^memory_isa_gfx1250_'
```

Coverage is representative rather than exhaustive. The current suite excludes
the exhaustive cross-product of S_BUFFER and VBUFFER widths, address modifiers,
and descriptor modes; the exhaustive FLAT width, atomic, and modifier matrix
across address spaces; the full atomic type/address-space matrix; cluster-mask
cross-products for clusters larger than two workgroups; physical multicast request
coalescing and timeout fidelity; cache, transaction-count, and prefetch behavior;
MWAIT; fault delivery; and timing fidelity.
Representative FLAT B32 routing across global, LDS, and scratch
addresses is covered. Cluster coverage pins clustered dispatch, workgroup ranks,
B32 load and async-to-LDS execution, and emitted M0, wait, and barrier lowering. All four
`M0[1:0]` workgroup-mask values are emitted and executed; M0=0, 1, and 2 have
destination-selection oracles, while M0=3 checks visible results for both requesting
workgroups. The suite does not prove that matching requests were physically coalesced. The
manifest records the same boundary for machine-readable audits.
The scratch misalignment case targets
`SH_MEM_CONFIG.alignment_mode=UNALIGNED`: its base-plus-immediate address is byte
offset 157, and its byte-exact oracle is not the expected result for modes that
automatically align DWORD accesses.

## Prerequisites

```bash
# Install Python packages in your virtual environment.
python -m pip install -r requirements.txt

# Check that the IREE tools are available.
command -v iree-compile iree-run-module

# Check ROCm SDK discovery, or set ROCM_PATH explicitly.
rocm-sdk path --root
```

## Run `tests/test_corpus.py`
Preview the selected pytest cases without running them:

```bash
pytest --collect-only tests/test_corpus.py
```

Run through rocjitsu with all valid test suites for that target:

```bash
rocjitsu --config /path/to/gfx1201.json -- \
  pytest tests/test_corpus.py \
  --target gfx1201 \
  --timeout 15
```

Run the rocjitsu corpus matrix for all configured gfx targets:

```bash
ROCM_VENV=path/to/.venv \
ROCJITSU_WORKSPACE=path/to/rocjitsu-workspace \ # contains configs and rocjitsu binary
ROCJITSU_EXE=path/to/rocjitsu-binary \
./scripts/run_rocjitsu_corpus_matrix.sh
```

Run selected suites:

```bash
rocjitsu --config /path/to/gfx1201.json -- \
  pytest tests/test_corpus.py \
  --target gfx1201 \
  --suite kernels,cts \
  --timeout 15
```

Run selected cases:

```bash
rocjitsu --config /path/to/gfx1201.json -- \
  pytest tests/test_corpus.py \
  --target gfx1201 \
  --suite cts \
  --case fpsan_wmma \
  --timeout 15
```

Run suite runtime commands through a wrapper:

```bash
pytest tests/test_corpus.py \
  --target gfx1201 \
  --run-wrapper "rocjitsu --config ${CONFIG} --"
```

Run with a list of tests to skip:

```bash
rocjitsu --config /path/to/gfx1201.json -- \
  pytest tests/test_corpus.py \
  --target gfx1201 \
  --skip-tests-config tests/gfx1201_skip_tests.example.json
```

Useful selectors:

- `--target <gfx target>`: target to run, for example `gfx942`, `gfx950`,
  `gfx1201`, or `gfx1250`.
- `--suite <iree|kernels|cts|dbt|semantics|llama|vulkan|race|aql|pm4>`: include a suite. Repeat or
  pass comma-separated values.
- `--exclude-suite <suite>`: exclude a suite.
- `--backend <backend>`: include a kernel backend such as `hipkittens`.
- `--exclude-backend <backend>`: exclude a kernel backend.
- `--case <selector>`: include a case by case id or selector name.
- `--exclude-case <selector>`: exclude a case.
- `--artifact-directory <path>`: write build artifacts, logs, and generated
  outputs somewhere other than `.pytest-artifacts`.
- `--run-wrapper <command>`: prepend a shell-style command prefix to supported
  suite runtime commands.
- `--comparison-run-wrapper <command>`: run each selected semantic program
  through a second wrapper and compare its typed results exactly with the
  self-checking `--run-wrapper` results. This option requires selecting only
  the `semantics` suite.
- `--comparison-required-stderr <text>`: require text in each comparison
  run's stderr; repeat for multiple external activation checks.
- `--timeout <seconds>`: fail an individual pytest case if it exceeds this
  runtime. This is provided by `pytest-timeout` and is not a timeout for the
  entire script; use `--session-timeout <seconds>` for a whole-session limit.
- `--skip-all-runs`: build or compile only where supported.
- `--dbt-corpus <path>`: packaged-HSACO extraction root for the opt-in `dbt`
  suite; defaults to `ROCJITSU_HSACO_CORPUS`.
- `--dbt-translator <path>`: `rj_dbt_translate` executable; it can also be
  resolved from `RJ_DBT_TRANSLATE`, `ROCJITSU_BUILD_DIR`, `ROCJITSU_BUILD`, or
  `PATH`.
- `--dbt-llvm-objdump <path>`: gfx1250-capable TheRock `llvm-objdump` used to
  disassemble each successful translated object; it can also be resolved from
  `ROCJITSU_DBT_LLVM_OBJDUMP`, beside the translator, or `PATH`.
- `--dbt-package-lock <path>`: consumer-owned producer-package versions,
  file-only manifest digest, and extraction-size rules.
- `--dbt-expected-failures <path>`: consumer-owned strict expected-failure
  manifest.
- `--dbt-expected-rewrites <path>`: consumer-owned manifest recording how
  many source instructions require rewriting in selected inputs.
- `--dbt-timeout <seconds>`: override the profile's per-object translation
  timeout.
- `--dbt-memory-limit-mib <MiB>`: override the profile's per-object translator
  resident-memory limit.
- `--dbt-allow-incomplete-corpus`: explicitly consume an extraction that
  records `"complete": false` solely because CCOB materialization was skipped.

## gfx1250 semantic run capture

The opt-in `semantics` suite builds standalone gfx1250 HIP programs, verifies
their declared source instructions, and runs them directly or through the
repository-wide wrapper:

```bash
ROCM_PATH=/path/to/rocm-sdk \
pytest tests/test_corpus.py \
  --target gfx1250 \
  --suite semantics \
  --run-wrapper "/path/to/launcher --config /path/to/config.json --"
```

The package also provides generic capture and comparison utilities. External
workflows choose simulator or physical hardware, original or prepared
binaries, environment variables, and provenance checks. See
[`corpus/semantics/gfx1250/README.md`](corpus/semantics/gfx1250/README.md) for
the build, capture, comparison, and hardware-golden flow.

## llama.cpp backend operator coverage

The opt-in `llama` suite runs 535 selected `test-backend-ops` cases that
compare the GGML HIP backend against its CPU reference. `corpus/llama/README.md`
covers how the inventory was selected and what the vendored sources contain.

Pytest builds `test-backend-ops` once for the selected target and then runs one
process per case. Under xdist, one worker holds a cross-worker build lock while
the other workers wait and reuse the completed executable. The CMake job count
matches the pytest worker count by default. Set `LLAMA_CORPUS_BUILD_WORKERS` on
the pytest command to override only the CMake `-j` value.

The build needs a ROCm SDK root providing `lib/cmake/hip/hip-config.cmake`,
hipBLAS, and rocBLAS:

```bash
export ROCM_PATH="$(rocm-sdk path --root)"

LLAMA_CORPUS_BUILD_WORKERS=16 \
pytest tests/test_corpus.py \
  --target gfx1201 \
  --suite llama \
  --timeout 15 \
  -n 8
```

Run the same cases through rocjitsu. The run wrapper applies to each harness
process, while pytest remains responsible for test timeouts:

```bash
LLAMA_CORPUS_BUILD_WORKERS=16 \
pytest tests/test_corpus.py \
  --target gfx1201 \
  --suite llama \
  --run-wrapper "rocjitsu --config /path/to/gfx1201.json --" \
  --timeout 15 \
  -n 8
```

The llama adapter has no internal timeout. Use the `pytest-timeout` option
`--timeout <seconds>` when a limit is needed. Every completed case writes
`<artifact-directory>/llama/<target>/cases/<op>.<digest>.log` with the
command, outcome, and captured output, plus a matching `*.outcome.json` record.

The slowest `gfx1201` case under rocjitsu needs about 14 seconds
serially, so eight workers contending for one GPU can push it over the limit and
report a timeout that a serial run does not reproduce. Re-run a lone unexpected
timeout without `-n` to confirm it, or raise pytest's `--timeout`.

Select cases by operator name, by case digest, or by the exact case string:

```bash
# Every MUL_MAT case.
pytest tests/test_corpus.py --suite llama --case MUL_MAT

# One case, by the digest that appears in its test id.
pytest tests/test_corpus.py --suite llama --case 67c2b413a2ab
```

`--case` splits on commas, so exact `OP(params)` strings only work through the
JSON lists of `--run-tests-config` and `--skip-tests-config`.

## Packaged gfx1250 HSACO extraction

The packaged-HSACO workflow inventories the gfx1250 code objects shipped in an
active TheRock/PyTorch venv. It deliberately stops at extraction so the same
content-addressed corpus can feed separate offline translation and analysis
workflows. The large generated corpus stays in ignored `results-*` directories
rather than being committed.

Install the explicit gfx1250 PyTorch device package into the same venv as
TheRock. Installing plain `torch` can select a build without the gfx1250
payload. The consumer supplies the requirements file so package updates and
their corresponding DBT expectations stay in one change:

```bash
export ROCM_VENV=/path/to/venv
export DBT_REQUIREMENTS=/path/to/requirements-gfx1250-dbt.txt

uv pip install \
  --python "$ROCM_VENV/bin/python" \
  -r "$DBT_REQUIREMENTS"

"$ROCM_VENV/bin/rocm-sdk" init
"$ROCM_VENV/bin/python" -c \
  'import torch; print(torch.__version__, torch.version.hip, torch.cuda.get_arch_list())'
```

Extract the packaged code objects:

```bash
"$ROCM_VENV/bin/python" scripts/extract_gfx1250_hsacos.py \
  --environment "$ROCM_VENV" \
  --destination results-gfx1250-packaged \
  --materialize-ccob
```

Additional unpacked ROCm distributions can be scanned into the same corpus.
The extractor combines these files with the selected venv package roots and
deduplicates identical code objects by their complete-HSACO SHA-256. For
example, the gfx1250 DBT corpus currently uses the July 26 multi-architecture
test distribution:

```bash
export TEST_DIST_VERSION=7.15.0a20260726
export TEST_DIST_ARCHIVE="$ROCM_VENV/therock-dist-linux-multiarch-tests-${TEST_DIST_VERSION}.tar.gz"
export TEST_DIST_ROOT="$ROCM_VENV/test-distribution-${TEST_DIST_VERSION}"

curl --fail --location \
  --output "$TEST_DIST_ARCHIVE" \
  "https://rocm.nightlies.amd.com/tarball-multi-arch/therock-dist-linux-multiarch-tests-${TEST_DIST_VERSION}.tar.gz"
printf '%s  %s\n' \
  0842af33a89376555df161b6a8d122dc32083fc2f4867ee7236b2258b479c567 \
  "$TEST_DIST_ARCHIVE" | sha256sum --check --strict
mkdir "$TEST_DIST_ROOT"
tar -xzf "$TEST_DIST_ARCHIVE" -C "$TEST_DIST_ROOT"

"$ROCM_VENV/bin/python" scripts/extract_gfx1250_hsacos.py \
  --environment "$ROCM_VENV" \
  --additional-root "$TEST_DIST_ROOT" \
  --destination results-gfx1250-packaged \
  --materialize-ccob
```

`--additional-root` is repeatable and each root must be beneath the selected
venv. This makes paths in `manifests/provenance.jsonl` independent of the
checkout or CI workspace location. Additional roots must not overlap.

The extractor covers:

- TheRock and PyTorch KPACK archives;
- loose loadable AMDGPU ELF code objects;
- gfx1250 entries in HIP offload bundles;
- directly embedded gfx1250 AMDGPU ELFs;
- AOTriton ZIP/AKS2 image stores;
- CCOB containers materialized through HIP.

All methods except CCOB are file-only. `--materialize-ccob` needs a visible
gfx1250 GPU and a working `/dev/kfd`; omit it for a fully offline extraction
subset. The resulting `summary.json` then has `"complete": false`, making the
omission explicit.

Deduplication is by the SHA-256 of the complete HSACO bytes. Each unique object
is written once as `objects/<sha256>.hsaco`; duplicate KPACK members, loose
files, embedded images, and AOTriton records retain separate entries in
`manifests/provenance.jsonl`. `summary.json` reports both `source_records` and
`unique_code_objects`, while `manifests/SHA256SUMS`,
`manifests/NON_CCOB_SHA256SUMS`, and `manifests/packages.json` preserve
integrity, the pinned file-only baseline, and environment details.

The extractor is deterministic for an unchanged environment: filesystem,
archive, record, and checksum orderings are canonical; JSON keys are sorted;
and generated manifests contain no timestamps or destination-dependent paths.
Two runs against the same venv should have identical `objects/` contents and
byte-identical files under `manifests/` plus an identical `summary.json`.

Verify every extracted object against its content-addressed filename:

```bash
(
  cd results-gfx1250-packaged
  sha256sum --quiet -c manifests/SHA256SUMS
)
```

Consumers should use `manifests/SHA256SUMS` or the flat `objects/*.hsaco`
directory as their input list. Translation results and policy belong in their
own result directory and should not be mixed back into the extraction corpus.

## Offline gfx1250 B0-to-A0 translation

Translation is a separate, read-only consumer of a completed extraction. The
`dbt` suite sends each unique object to `rj_dbt_translate` with input revision
`b0` and output revision `a0`. It verifies each input hash and checks
code-object output has bounded ELF tables, executable loadable content, and a
non-empty AMDGPU metadata note. Hash-pinned objects selected by the consumer additionally
run in diff mode and must reproduce the expected number of source instructions
requiring rewrite. The output instruction sequence remains free to change. The
pinned profile gives each translator process a 30-second timeout and 4 GiB
resident-memory limit, while stdout and stderr are spooled to temporary files
so large outputs do not accumulate in pytest worker memory. Every successful
output must also disassemble with the selected TheRock `llvm-objdump`,
independently exercising LLVM's ELF and gfx1250 ISA readers.

The consumer-owned package lock ties the extraction to its producer packages.
It records the relevant TheRock, PyTorch, and Triton versions, the file-only
manifest digest, and object-count rules. Collection fails before any xfail or
rewrite expectation is applied if the extraction does not match that lock.
Expected failures and rewrites are consumer-owned as well, so package and
translator updates can adjust all coupled inputs in one change.

Keep extraction and translation as separate commands, but sequence them so
pytest only runs after extraction succeeds:

```bash
export ROCM_VENV=/path/to/venv
export ROCJITSU_HSACO_CORPUS="$PWD/results-gfx1250-packaged"

"$ROCM_VENV/bin/python" scripts/extract_gfx1250_hsacos.py \
  --environment "$ROCM_VENV" \
  --destination "$ROCJITSU_HSACO_CORPUS" \
  --materialize-ccob &&
"$ROCM_VENV/bin/python" -m pytest tests/test_corpus.py \
  --target gfx1250 \
  --suite dbt \
  --dbt-translator /path/to/build/tools/rj_dbt_translate \
  --dbt-llvm-objdump /path/to/therock/lib/llvm/bin/llvm-objdump \
  --dbt-package-lock /path/to/package_lock.json \
  --dbt-expected-failures /path/to/expected_failures.json \
  --dbt-expected-rewrites /path/to/expected_rewrites.json \
  -n 8
```

An offline extraction that intentionally omitted GPU-only CCOB materialization
has `"complete": false`. Opt in explicitly when testing that subset:

```bash
pytest tests/test_corpus.py \
  --target gfx1250 \
  --suite dbt \
  --dbt-translator /path/to/build/tools/rj_dbt_translate \
  --dbt-llvm-objdump /path/to/therock/lib/llvm/bin/llvm-objdump \
  --dbt-package-lock /path/to/package_lock.json \
  --dbt-expected-failures /path/to/expected_failures.json \
  --dbt-expected-rewrites /path/to/expected_rewrites.json \
  --dbt-allow-incomplete-corpus \
  -n 8
```

Expected failures are keyed by the full input SHA-256 and additionally constrain
the failure class, process return code, and diagnostic. An unlisted failure,
changed diagnostic, timeout of the wrong object, or successful translation of
an xfailed object fails the suite. Only expected and unexpected failures write
diagnostic logs. Successful output stays file-backed during validation and is
deleted afterward.

### HIP file-size limits

The standalone [file-limit matrix](corpus/runtime/file-limits/README.md) runs
18 local/daemon scenarios against a supplied rocjitsu build. It covers limits
changed before or after HIP initialization, inherited limits, and post-fork
initialization, with default and host-sanitized build instructions.
