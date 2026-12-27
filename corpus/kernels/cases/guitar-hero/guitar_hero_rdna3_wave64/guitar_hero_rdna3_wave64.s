; gfx1100 and gfx1151 wave64, one wave per independent workgroup.
.ifdef GH_RDNA35
.amdgcn_target "amdgcn-amd-amdhsa--gfx1151"
.else
.amdgcn_target "amdgcn-amd-amdhsa--gfx1100"
.set GH_RDNA35, 0
.endif
.set GH_CHECKPOINT_COUNT, 16 + 5*GH_RDNA35
.amdhsa_code_object_version 6
.text
.include "rdna3_checkpoint.inc"
.include "rdna3_wmma.inc"
.include "scalar_math.inc"

.if GH_RDNA35
gh_entry guitar_hero_rdna35_wave64
.else
gh_entry guitar_hero_rdna3_wave64
.endif
s_load_b128 s[4:7], s[0:1], 0
s_load_b64 s[8:9], s[0:1], 16
s_load_b32 s11, s[0:1], 24
s_waitcnt lgkmcnt(0)
s_mul_i32 s12, s2, GH_CHECKPOINT_COUNT*512
s_add_u32 s4, s4, s12
s_addc_u32 s5, s5, 0
v_and_b32 v3, 63, v0
v_mov_b32 v60, 0x811c9dc5
v_mov_b32 v61, 0x243f6a88

clear_results
gh_classify vcc, 1100, 64, .l
checkpoint 0

gh_rdna3_wmma_factors 0
gh_rdna3_wmma_f32 v_wmma_f32_16x16x16_f16, 64
checkpoint 1

gh_rdna3_wmma_packed v_wmma_f16_16x16x16_f16, 64, 0, 0, 0
checkpoint 2

gh_rdna3_wmma_packed v_wmma_f16_16x16x16_f16, 64, 0, 0, 1
checkpoint 3

gh_rdna3_wmma_packed v_wmma_f16_16x16x16_f16, 64, 0, 1, 0
checkpoint 4

gh_rdna3_wmma_packed v_wmma_f16_16x16x16_f16, 64, 0, 1, 1
checkpoint 5

gh_rdna3_wmma_factors 1
gh_rdna3_wmma_f32 v_wmma_f32_16x16x16_bf16, 64
checkpoint 6

gh_rdna3_wmma_packed v_wmma_bf16_16x16x16_bf16, 64, 1, 0, 0
checkpoint 7

gh_rdna3_wmma_packed v_wmma_bf16_16x16x16_bf16, 64, 1, 0, 1
checkpoint 8

gh_rdna3_wmma_packed v_wmma_bf16_16x16x16_bf16, 64, 1, 1, 0
checkpoint 9

gh_rdna3_wmma_packed v_wmma_bf16_16x16x16_bf16, 64, 1, 1, 1
checkpoint 10

.include "cross_lane.inc"
gh_xlane_read_lanes 1100, 64, vcc
checkpoint 11
gh_xlane_swizzle 1100
checkpoint 12
gh_xlane_quarters 1100, 64, vcc
checkpoint 13
gh_xlane_permlane 1100, 64
checkpoint 14

.include "float_atomics.inc"
gh_float_atomics 1100, 64, s2
checkpoint 15

.if GH_RDNA35
.include "rdna35_scalar.inc"
gh_scalar_arithmetic f32, 0xbfc00000, 0x40100000
checkpoint 16
gh_scalar_arithmetic f16, 0xbe00, 0x4080
checkpoint 17
gh_scalar_conversions
checkpoint 18
gh_scalar_compare f32, 0x7fc00000
checkpoint 19
gh_scalar_compare f16, 0x7e00
checkpoint 20
.endif

s_waitcnt_vscnt null, 0
s_endpgm
.Lend:
.macro gh_descriptor name, gpu
.size \name, .Lend-\name
.rodata
.p2align 6
.amdhsa_kernel \name
  .amdhsa_group_segment_fixed_size 0
  .amdhsa_private_segment_fixed_size 0
  .amdhsa_kernarg_size 40
  .amdhsa_user_sgpr_count 2
  .amdhsa_user_sgpr_kernarg_segment_ptr 1
  .amdhsa_wavefront_size32 0
  .amdhsa_system_sgpr_workgroup_id_x 1
  .amdhsa_system_vgpr_workitem_id 0
  .amdhsa_next_free_vgpr 64
  .amdhsa_next_free_sgpr 16
  .amdhsa_reserve_vcc 1
  .amdhsa_dx10_clamp 1
  .amdhsa_ieee_mode 1
  .amdhsa_float_round_mode_32 0
  .amdhsa_float_round_mode_16_64 0
  .amdhsa_float_denorm_mode_32 3
  .amdhsa_float_denorm_mode_16_64 3
  .amdhsa_workgroup_processor_mode 1
  .amdhsa_memory_ordered 1
  .amdhsa_forward_progress 1
.end_amdhsa_kernel
.amdgpu_metadata
---
amdhsa.version: [1, 2]
amdhsa.target: amdgcn-amd-amdhsa--\gpu
amdhsa.kernels:
  - .name: \name
    .symbol: \name\().kd
    .kernarg_segment_size: 40
    .kernarg_segment_align: 8
    .group_segment_fixed_size: 0
    .private_segment_fixed_size: 0
    .wavefront_size: 64
    .sgpr_count: 16
    .vgpr_count: 64
    .max_flat_workgroup_size: 64
    .reqd_workgroup_size: [64, 1, 1]
    .args:
      - { .name: output, .offset: 0, .size: 8, .value_kind: global_buffer, .address_space: global }
      - { .name: trace, .offset: 8, .size: 8, .value_kind: global_buffer, .address_space: global }
      - { .name: seed, .offset: 16, .size: 4, .value_kind: by_value }
      - { .name: checkpoint, .offset: 20, .size: 4, .value_kind: by_value }
      - { .name: stop, .offset: 24, .size: 4, .value_kind: by_value }
      - { .name: workspace, .offset: 32, .size: 8, .value_kind: global_buffer, .address_space: global }
...
.end_amdgpu_metadata
.endm
.if GH_RDNA35
gh_descriptor guitar_hero_rdna35_wave64, gfx1151
.else
gh_descriptor guitar_hero_rdna3_wave64, gfx1100
.endif
.section .note.GNU-stack,"",@progbits
