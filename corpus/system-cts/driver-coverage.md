# gfx1250 PCI and VFIO-user driver coverage

This audit follows the compute paths exercised by QEMU 10.1.0
(`f8b2f64e2`, q35 TCG with the project's PCIe patches), Linux
`6.17.0-23-generic`, and the unmodified `amdgpu-31.50` module built from
`48f2f4486a8d`. The guests use the pinned July ROCm SDK. The usual guest
profile sets `emu_mode=1` and enables common, GMC, IH, GFX, SDMA and MES.
The recovery case enables DPM and extends the IP block mask from `0x3f` to
`0x7f` to include the SMU. [Guest build recipe](guest/README.md)

| Interface | Driver and QEMU consumers | What the suite checks |
| --- | --- | --- |
| PCI enumeration and BARs | QEMU queries device and region information. The driver enables the PCI function in `amdgpu_pci_probe`, maps registers through BAR5 and doorbells through BAR2, and checks whether the PCIe path supports atomic requests to the root. | `VfioTransport` reads PCI identity and capabilities over a socket. QEMU guests bind the stock driver, register KFD devices and execute on each function. `GuestLimitedVram` measures the assigned BAR0 and driver VRAM in the guest. |
| Guest RAM, VRAM and GART | QEMU's `vfio_user_dma_map` and `vfio_user_dma_unmap` translate guest memory regions into protocol operations. GMC v12 enables GART. KFD separately allocates and maps process GPU virtual memory. | The socket client verifies DMA bytes after unmap and remap at the same IOVA. Native host tests cover typed atomics and cross-window failure atomicity. `GuestPod` checks payloads and guards on simultaneous device allocations over repeated copies. `GuestLimitedVram` checks an allocation failure followed by successful work in the same process. |
| GPU page-table updates | `amdgpu_vm.c` selects CPU or SDMA updates. The SDMA VM backend in `amdgpu_vm_sdma.c` calls the SDMA v7.1 copy, write and PTE/PDE generation functions. | `GuestPeer` selects GPU updates and requires the SDMA-specific `amdgpu_vm_copy_ptes` tracepoint during the HIP workload. The CPU-update control produced zero such events. Other guest cases retain CPU updates. Native SDMA tests check the generated entries and interrupted write progress. |
| Queues, doorbells and completion | KFD mmaps doorbells and its queue manager submits MES queue add/remove operations. SDMA v7.1 emits IBs and fences. | Guests run kernels, SDMA copies and independent RCCL ranks. The native MES test checks that queue removal writes back the SDMA read pointer before acknowledgement and that a restored queue resumes at that pointer. |
| Interrupts | QEMU installs and replaces VFIO-user trigger eventfds. Its PCI MSI-X core mediates guest masking. The stock driver requests one vector per function, and its ISR drains the IH ring. | The socket client checks eventfd replacement, disable and rearm. `GuestPod` requires independent vector progress for both PCI functions in each guest. `GuestRecovery` requires IH progress while masked, no IRQ count increase until unmask, and the driver's successful IB self-test. Per-function counts alone do not identify an interrupt's source. |
| Peer memory and communicators | PCIe peer BAR mappings, KFD process mappings and HIP IPC carry local transfers. The guest NICs carry inter-node NET/Socket channels. | `GuestPeer` checks exact addresses and lengths of eight reads per direction and owner refetch after a peer write. `GuestPod` checks mixed IPC and NET/Socket channels and numerical results on eight ranks. `GuestNetwork` checks the network-only path in two independent QEMU guests. |
| Reset, disconnect and reprobe | VFIO-user device reset and disconnect, driver-requested MODE2 reset, and PCI driver removal each have different owners and teardown sequences. | The socket client checks quiesce, revocation and disconnect. `GuestRecovery` requires a successful full MODE2 reset of the selected BDF and fresh peer HIP work. The separate strict `GuestRebind` case checks unbind, reprobe and data, and rejects the `WARNING:`, `Oops:` and `Kernel panic` log markers. |

The external transport tests drive the modeled GPU through CLI-created sockets.
Native rocjitsu tests use synthetic devices to isolate host and grant lifetimes.
The live guest cases use the pinned guest driver. The
daemon-only topology and RCCL tests do not boot QEMU. The native MES and SDMA
tests stay with rocjitsu because they observe queue state at transitions the
guest cannot directly inspect.

## Qualification limits

* The pinned QEMU returns a zero guest-visible MSI-X pending bit while a
  masked interrupt is pending. Its vfio-user PBA read forwards to the server,
  while the TCG MSI-X core tracks the masked event locally. Suppression and
  delivery after unmask both passed. Running `GuestRecovery` with
  `--require-msix-pba` checks that bit while masked and returns failure if it
  stays clear. [QEMU PBA read](https://github.com/qemu/qemu/blob/f8b2f64e2336a28bf0d50b6ef8a7d8c013e9bcf3/hw/vfio-user/pci.c#L35)
* The pinned driver emits two buddy-allocator warnings on removal, including
  on a cold unbind before userspace runs. Reprobe and fresh HIP work can
  succeed despite those warnings. `GuestRebind` reports failure in this
  configuration. [Case and reproducer](README.md#stock-driver-pci-unbind-and-reprobe)
* With a 256 MiB VRAM limit and no BIOS, the driver reserves 150 MiB for
  firmware. KFD rejected the pinned RCCL code allocation with `ENOMEM`.
  The positive 256 MiB qualification uses the guarded HIP workload. The
  numerical NET/Socket workload uses 1 GiB of VRAM behind a 256 MiB BAR.
  [Driver reservation](https://github.com/ROCm/amdgpu/blob/48f2f4486a8dc6122195fa8755b6a1a6ee2ad3e2/drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c#L2019)
* The guest reset is administrator-triggered between HIP processes. A hardware
  hang, automatic recovery with work in flight, forced rebind with running
  queues, PCI AER, platform power
  management, and production firmware bring-up require separate witnesses.
  The live suite runs TCG on one host. KVM, migration, SR-IOV, cross-host xGMI,
  other GPU and driver versions, and hardware timing are outside this
  qualification. The endpoint does not advertise peer atomic completion.

The GPU page-table and recovery cases require simulator support for the
gfx1250 SDMA PTE/PDE generation packet and the SMU 15.0.8 MODE2 mailbox.
Post-reprobe work additionally requires register-backed SDMA rings to accept
new parameters after driver unbind. To reproduce CI, use the rocm-systems
revision selected by the [VFIO workflow](../../.github/workflows/vfio-system-cts.yml)
in this corpus checkout. The corpus owns the workload controllers, guest
images and evidence checks. It calls the simulator's generic `run-vfio-guest.py`
with explicit inputs.

The [pinned amdgpu and amdkfd sources](https://github.com/ROCm/amdgpu/tree/48f2f4486a8dc6122195fa8755b6a1a6ee2ad3e2/drivers/gpu/drm/amd),
[QEMU device client](https://github.com/qemu/qemu/blob/f8b2f64e2336a28bf0d50b6ef8a7d8c013e9bcf3/hw/vfio-user/device.c),
and [QEMU DMA container](https://github.com/qemu/qemu/blob/f8b2f64e2336a28bf0d50b6ef8a7d8c013e9bcf3/hw/vfio-user/container.c)
define the audited paths.
