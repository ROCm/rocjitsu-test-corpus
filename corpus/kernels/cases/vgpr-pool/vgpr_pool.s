; Copyright (c) 2026 Advanced Micro Devices, Inc.
; SPDX-License-Identifier: MIT

; 512 work-items in CU mode. Each SIMD holds eight Wave32 or four Wave64
; waves, both consuming exactly 1536 Wave32 VGPRs at 192 VGPRs per thread.
.amdgcn_target "amdgcn-amd-amdhsa--gfx1151"
.amdhsa_code_object_version 6
.text
.protected vgpr_pool
.globl vgpr_pool
.type vgpr_pool,@function
.p2align 8
vgpr_pool:
s_load_b64 s[2:3], s[0:1], 0
; Give every (work-item, VGPR) pair a distinct value. All 192 registers
; must stay live while the waves wait for the rest of the workgroup.
v_lshlrev_b32 v0, 8, v0
.altmacro
.macro fill reg
v_add_nc_u32 v\reg, \reg, v0
.endm
.set r, 1
.rept 191
fill %r
.set r, r+1
.endr
s_waitcnt lgkmcnt(0)
s_barrier
v_mul_lo_u32 v0, 3, v0
global_store_b32 v0, v0, s[2:3]
.macro save reg
global_store_b32 v0, v\reg, s[2:3] offset:4*\reg
.endm
.set r, 1
.rept 191
save %r
.set r, r+1
.endr
s_waitcnt_vscnt null, 0
s_endpgm
.Lend:
.size vgpr_pool, .Lend-vgpr_pool

.rodata
.p2align 6
.amdhsa_kernel vgpr_pool
  .amdhsa_group_segment_fixed_size 0
  .amdhsa_private_segment_fixed_size 0
  .amdhsa_kernarg_size 8
  .amdhsa_user_sgpr_count 2
  .amdhsa_user_sgpr_kernarg_segment_ptr 1
  .amdhsa_wavefront_size32 (64-WAVE_SIZE)/32
  .amdhsa_system_sgpr_workgroup_id_x 1
  .amdhsa_system_vgpr_workitem_id 0
  .amdhsa_next_free_vgpr 192
  .amdhsa_next_free_sgpr 4
  .amdhsa_workgroup_processor_mode 0
  .amdhsa_memory_ordered 1
  .amdhsa_forward_progress 1
.end_amdhsa_kernel

.macro metadata wave
.amdgpu_metadata
---
amdhsa.version: [1, 2]
amdhsa.target: amdgcn-amd-amdhsa--gfx1151
amdhsa.kernels:
  - .name: vgpr_pool
    .symbol: vgpr_pool.kd
    .kernarg_segment_size: 8
    .kernarg_segment_align: 8
    .group_segment_fixed_size: 0
    .private_segment_fixed_size: 0
    .wavefront_size: \wave
    .sgpr_count: 4
    .vgpr_count: 192
    .max_flat_workgroup_size: 512
    .reqd_workgroup_size: [512, 1, 1]
    .args:
      - { .name: output, .offset: 0, .size: 8, .value_kind: global_buffer, .address_space: global }
...
.end_amdgpu_metadata
.endm
metadata %WAVE_SIZE
.section .note.GNU-stack,"",@progbits
