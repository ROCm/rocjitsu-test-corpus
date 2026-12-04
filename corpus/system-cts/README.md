# VFIO and multi-node system CTS

The gfx1250 system CTS exercises a VFIO-enabled rocjitsu build through a real
VFIO-user client, a two-GPU Linux guest, and RCCL communicators that span
multiple logical nodes. The corpus owns the workloads, expected results, and
test registration. The transport harness links against the selected rocjitsu
build so that reset and fault-injection cases can observe internal state. The
[driver coverage audit](driver-coverage.md) maps each case to its QEMU and
amdgpu/amdkfd consumers and records the known qualification gaps.

| Case | Execution and required evidence |
| --- | --- |
| `VfioTransport` | A real Unix-socket client negotiates a device, maps memory, exercises guest atomics, runs a GART peer transfer, and checks interrupts, quiesce, unmap, reset, and disconnect. |
| `VfioSocketAliases` and `Launcher.*` | CLI rejection and process lifecycle, including child failure, readiness, isolation, and cleanup. |
| `Network` | Two daemon nodes, one GPU each. Both ranks must pass all five numerical collectives and report NET/Socket channels. |
| `FourNodeMI455X.node0` through `.node3` | Launch each node of the shipped four-node MI455X configuration. Check its two KFD GPU IDs, names, unique IDs, PCI device IDs and gfx target, then require HIP to enumerate exactly two devices. |
| `EmulatedPod` | Four daemons, two GPUs per node. Eight ranks exercise local P2P and inter-node NET/Socket at two payload sizes. Route totals must agree with the fabric trace. |
| `GuestPeer` | A stock-driver two-GPU QEMU guest uses SDMA for page-table updates. It must emit the driver's SDMA-only `amdgpu_vm_copy_ptes` tracepoint during the probe. Check the cached owner value before and after a four-byte peer write, then verify guarded reads across page boundaries on both peers against the exact addresses and lengths in the server trace. |
| `GuestRecovery` | Mask the first GPU’s MSI-X vector while the stock driver runs its IB ring self-test. Require the IH write pointer to advance with no delivered IRQ, then unmask and require IRQ delivery and a successful IB test without a fence fallback on that GPU. The stock driver then resets that GPU through its admin debugfs entry. Require same-device MODE2 and kernel recovery success, debugfs status zero, and fresh two-GPU HIP work with checked peer data before and after. |
| `GuestLimitedVram` | Boot the two-node manifest's single local PCI function with a 256 MiB VRAM limit. Verify BAR0 and the driver's VRAM size in sysfs. Require an oversized HIP allocation to fail, then check four guarded host/device copy rounds on the same GPU. |
| `GuestNetwork` | Two QEMU guests with one VFIO GPU each run all five collectives over virtio NET/Socket. The configured payload is 1,026 floats (4,104 bytes). Each rank checks its 513-float share (2,052 bytes) of the ReduceScatter result. |
| `GuestPod` | Four QEMU guests run byte-checked HIP transfers on both devices before the eight-rank RCCL workload. Each node keeps both allocations live, varies the payload by device and round, and verifies guards through page and 4 MiB transfers. The guest MSI-X interrupt count must advance on each PCI function's own vector during these transfers. The controller checks every rank, both collective sizes, the driver module hash, local and network channels, and lossless directed effect traces. |

The multi-node cases run on one Linux host. The QEMU guests use distinct TCP/IP
stacks, a virtio NIC per guest and a local multicast segment. These tests
qualify functional data movement and ordering. The four-node pods select HIP
IPC for intra-node peers and RCCL NET/Socket between nodes. The two-node guest
control disables RCCL P2P and shared memory. The guests execute
gfx1250 workloads directly with ROCr HotSwap disabled. Hardware link bandwidth and
cross-host deployment require separate measurements. The four-guest test
allocates four vCPUs and 12 GiB per guest and uses QEMU TCG.

The pinned driver reserves 150 MiB of VRAM for firmware on this GPU without a
BIOS. At a 256 MiB VRAM limit, KFD rejected the pinned RCCL code object's
122,630,144-byte allocation with `ENOMEM`. The NET/Socket collective case
uses the same 256 MiB BAR0 with 1 GiB of driver-managed VRAM.

With QEMU 10.1.0 at `f8b2f64e2`, the `GuestRecovery` console records a
zero guest-visible pending-bit array (PBA) while the IH write pointer advances
and vector zero is masked. The vfio-user client's `vfio_user_pba_read()`
forwards the read to the server while QEMU retains its local pending vector.
The case asserts IRQ suppression and delivery and records the PBA for diagnosis.
To check the pending bit as a strict requirement, run the following diagnostic
with the pinned q35 TCG guest. The guest gives the bit time to appear while
masked, then restores the vector and finishes the workload. The runner returns
failure if bit zero stayed clear.

```sh
python3 "$CORPUS/corpus/system-cts/run_workload.py" GuestRecovery --require-msix-pba \
  --source "$ROCJITSU" --rocjitsu "$BUILD/tools/rocjitsu/rocjitsu" \
  --rank "$BUILD/tests/hip_rccl_gfx1250_test" --guest-inputs "$GUEST_WORK/images/inputs.json"
```

## CI

The [corpus workflow](../../.github/workflows/vfio-system-cts.yml) runs on
relevant pull requests, pushes to `develop`, and manual dispatch. It builds
the rocm-systems revision pinned in that workflow and tests this checkout.
Use that revision to reproduce the corpus job locally. Restore tracking of
`develop` once it supports this suite. The rocm-systems Release job builds
its own simulator checkout and selects the corpus revision in its workflow.

Both lanes run the socket transport and launcher checks first. They restore
a checksummed QEMU/kernel/AMDGPU base or build it from upstream sources on a
cache miss. Each run builds its two initramfs images using the simulator's
rank binary and the [guest SDK pins](guest/requirements.txt), then requires
all eleven workload cases. The daemon and topology tests use the host Release
SDK. The guest pin is independent so a host SDK update cannot silently
change what the stock kernel driver runs.

The job needs an x86-64 Ubuntu 24.04 runner with memory for four guests,
local Unix sockets, multicast networking and network access for provisioning.
Allow 1 GiB of writable space at `/dev/shm` for the host RCCL workloads. The
pinned host library allocates a 39.4 MiB proxy pool per rank. CI mounts a
private job volume there. The workloads run without a host GPU or `/dev/kvm`.
CI uploads workload logs and pod result JSON for seven days. Successful corpus
runs on `develop` and manual dispatch also upload the guest bundle and SHA-256
for 14 days.

## Run locally

Set `ROCJITSU` to
the absolute path to its `emulation/rocjitsu` directory. CMake reads
`ROCJITSU_SYSTEM_CTS_DIR` and adds the `vfio_system_cts` target. To repeat a
specific CI run, use the simulator commit recorded by that run's checkout step.

Set `CORPUS` to the absolute path to the `rocjitsu-test-corpus` root, `BUILD`
to a Release build directory, and `GUEST_WORK` to a short absolute output path.
Install the corpus pytest requirements and a gfx1250 SDK with HIP and RCCL.
Set `ROCM_PATH` to the SDK root (`rocm-sdk path --root` for wheel installs).

```sh
export LD_LIBRARY_PATH="$ROCM_PATH/lib:${LD_LIBRARY_PATH:-}"
cmake -S "$ROCJITSU" -B "$BUILD" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$ROCM_PATH/lib/llvm/bin/amdclang" \
  -DCMAKE_CXX_COMPILER="$ROCM_PATH/lib/llvm/bin/amdclang++" \
  -DROCJITSU_ENABLE_VFIO=ON -DROCJITSU_SYSTEM_CTS_DIR="$CORPUS/corpus/system-cts" \
  -DROCJITSU_CTS_GUEST_INPUTS="$GUEST_WORK/images/inputs.json"
cmake --build "$BUILD" --target rocjitsu_bin rocjitsu_shared rocjitsu_hooks \
  rj_ip_discovery hip_rccl_gfx1250_test_target vfio_system_cts
```

Build the guest base and images using the [guest recipe](guest/README.md),
then run the suite from the corpus checkout.

```sh
cd "$CORPUS"
python -m pytest tests/test_corpus.py --suite system-cts --target gfx1250 \
  --binary-dir "$BUILD/tests/system-cts" -v -ra
```

Add `--case four-node` to select the four node checks plus the emulated and QEMU
eight-rank pods. Use `--case GuestPeer` for the two-GPU coherence case alone.
The six host transport and launcher checks can run before preparing guest
inputs with `ctest --test-dir "$BUILD/tests/system-cts" -LE workload --output-on-failure`.
Pytest writes a verbose log per case under `.pytest-artifacts/system-cts/gfx1250`.
Set `ROCJITSU_CTS_LOG_DIR` to a short absolute path to collect raw guest,
server and rank outputs and the pod result JSON.

## Stock-driver PCI unbind and reprobe

Run the strict `GuestRebind` conformance case independently of the passing CI
matrix. It exercises both GPUs, unbinds one function through the guest's PCI
driver sysfs interface, checks that its DRM nodes disappear while the other GPU
stays bound, and binds it again. A fresh HIP process verifies data on both
functions. The case fails on a guest log containing `WARNING:`, `Oops:` or
`Kernel panic`, a failed probe or workload, or the five-minute host timeout.

```sh
python3 "$CORPUS/corpus/system-cts/run_workload.py" GuestRebind \
  --source "$ROCJITSU" --rocjitsu "$BUILD/tools/rocjitsu/rocjitsu" \
  --rank "$BUILD/tests/hip_rccl_gfx1250_test" --guest-inputs "$GUEST_WORK/images/inputs.json"
```

The pinned `amdgpu-31.50` module issues `amdgpu_buddy_fini` warnings during
removal even when the function has had no userspace clients. Its direct-load
SDMA teardown clears the per-instance firmware buffer handles before freeing
them. A successful post-reprobe HIP run still leaves this case failing. Rebuild
the peer initramfs after updating the corpus so it includes the rebind step.
[Pinned SDMA teardown](https://github.com/ROCm/amdgpu/blob/48f2f4486a8dc6122195fa8755b6a1a6ee2ad3e2/drivers/gpu/drm/amd/amdgpu/sdma_v7_1.c#L1350)
[Instance cleanup](https://github.com/ROCm/amdgpu/blob/48f2f4486a8dc6122195fa8755b6a1a6ee2ad3e2/drivers/gpu/drm/amd/amdgpu/amdgpu_sdma.c#L188)
