.amdgcn_target "amdgcn-amd-amdhsa--gfx1036"
.amdhsa_code_object_version 6
.text
.protected guitar_hero_gfx1036_wave32
.globl guitar_hero_gfx1036_wave32
.type guitar_hero_gfx1036_wave32,@function
.p2align 8
.include "rdna2_gfx1036.inc"

guitar_hero_gfx1036_wave32:
gh_gfx1036 32, vcc_lo
.Lend:
.size guitar_hero_gfx1036_wave32, .Lend-guitar_hero_gfx1036_wave32
.rodata
.p2align 6
.amdhsa_kernel guitar_hero_gfx1036_wave32
  .amdhsa_group_segment_fixed_size 256
  .amdhsa_private_segment_fixed_size 0
  .amdhsa_kernarg_size 40
  .amdhsa_user_sgpr_count 2
  .amdhsa_user_sgpr_kernarg_segment_ptr 1
  .amdhsa_wavefront_size32 1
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
amdhsa.target: amdgcn-amd-amdhsa--gfx1036
amdhsa.kernels:
  - .name: guitar_hero_gfx1036_wave32
    .symbol: guitar_hero_gfx1036_wave32.kd
    .kernarg_segment_size: 40
    .kernarg_segment_align: 8
    .group_segment_fixed_size: 256
    .private_segment_fixed_size: 0
    .wavefront_size: 32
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
.section .note.GNU-stack,"",@progbits
