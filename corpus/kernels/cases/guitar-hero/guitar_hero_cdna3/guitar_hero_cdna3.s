; gfx942, wave64, one wave per independent workgroup.
; v0=local id, v16:31=checkpoint results, v60:61=rolling digest.
.amdgcn_target "amdgcn-amd-amdhsa--gfx942"
.amdhsa_code_object_version 6
.text
.globl guitar_hero_cdna3
.type guitar_hero_cdna3,@function
.p2align 8

.macro clear_results
.irp r,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
v_mov_b32 v\r, 0
.endr
.endm
.macro fold_results
; Ordered rolling hashes observe result bits, including inactive lanes.
.irp r,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
v_xor_b32 v60, v60, v\r
v_mov_b32 v64, 0x01000193
v_mul_lo_u32 v60, v64, v60
v_alignbit_b32 v61, v61, v61, 27
v_add_u32 v61, v61, v\r
v_xor_b32 v61, 0x9e3779b9, v61
.endr
.endm

.macro checkpoint id
; The same binary supports smoke checks, timing and checkpoint dumps.
s_cmp_eq_u32 s9, \id+1
s_cbranch_scc0 .Lno_trace\@
v_lshlrev_b32 v62, 6, v0
global_store_dwordx4 v62, v[16:19], s[6:7] offset:0
global_store_dwordx4 v62, v[20:23], s[6:7] offset:16
global_store_dwordx4 v62, v[24:27], s[6:7] offset:32
global_store_dwordx4 v62, v[28:31], s[6:7] offset:48
.Lno_trace\@:
fold_results
v_lshlrev_b32 v62, 3, v0
v_add_u32 v62, 512*\id, v62
global_store_dwordx2 v62, v[60:61], s[4:5]
s_cmp_eq_u32 s11, \id+1
s_cbranch_scc0 .Lcontinue\@
s_waitcnt 0
s_endpgm
.Lcontinue\@:
.endm
guitar_hero_cdna3:
s_mov_b32 s68, s2
s_load_dwordx4 s[4:7], s[0:1], 0
s_load_dwordx2 s[8:9], s[0:1], 16
s_load_dword s11, s[0:1], 24
s_waitcnt 0
; Two user SGPRs place workgroup id X in s2; s68 preserves it.
s_mul_i32 s12, s68, 7168
s_add_u32 s4, s4, s12
s_addc_u32 s5, s5, 0
v_mov_b32 v64, 0x2c9277b5
v_mul_lo_u32 v1, v64, v0
v_xor_b32 v1, s8, v1
v_bfrev_b32 v2, v1
v_and_b32 v3, 63, v0
v_cvt_f32_u32 v4, v3
v_mov_b32 v64, 0.25
v_fma_f32 v4, v4, v64, -2.0
v_add_f32 v5, |v4|, 1.0
v_mov_b32 v64, 0.0625
v_mul_f32 v6, v4, v64
v_mov_b32 v60, 0x811c9dc5
v_mov_b32 v61, 0x243f6a88

; Checkpoint 0: FP32 math
clear_results
v_rcp_f32 v16, v5
v_rsq_f32 v17, v5
v_sqrt_f32 v18, v5
v_exp_f32 v19, v4
v_log_f32 v20, v5
v_sin_f32 v21, v6
v_cos_f32 v22, v6
v_fract_f32 v23, v4
v_med3_f32 v24, v4, v5, v6
v_and_b32 v8, 7, v1
v_sub_u32 v8, v8, 4
v_ldexp_f32 v25, v4, v8
checkpoint 0

; Checkpoint 1: FP16 math and dot
clear_results
v_cvt_f16_f32 v8, v5
v_cvt_f16_f32 v9, v4
v_cvt_f16_f32 v10, v6
v_rcp_f16 v16, v8
v_rsq_f16 v17, v8
v_sqrt_f16 v18, v8
v_sin_f16 v19, v10
v_cos_f16 v20, v10
v_fract_f16 v21, v9
v_lshl_or_b32 v11, v9, 16, v8
v_lshl_or_b32 v12, v10, 16, v9
v_dot2_f32_f16 v22, v11, v12, v6
checkpoint 1

; Checkpoint 2: FP64 math
clear_results
v_cvt_f64_f32 v[8:9], v5
v_cvt_f64_f32 v[10:11], v4
v_rcp_f64 v[16:17], v[8:9]
v_rsq_f64 v[18:19], v[8:9]
v_sqrt_f64 v[20:21], v[8:9]
v_fract_f64 v[22:23], v[10:11]
v_and_b32 v12, 7, v1
v_sub_u32 v12, v12, 4
v_ldexp_f64 v[24:25], v[10:11], v12
checkpoint 2

; The four accumulator registers are separate from VGPRs on gfx942.
; Keep the inputs finite and restrict the encoded FP8 path to FNUZ operands.
.macro mfma_inputs type, a, b
v_mov_b32 v8, \a
v_xor_b32 v9, v8, v3
v_mov_b32 v10, \b
v_mov_b32 v11, v10
\type a[0:3], v[8:9], v[10:11], 0
s_nop 8
v_accvgpr_read_b32 v16, a0
v_accvgpr_read_b32 v17, a1
v_accvgpr_read_b32 v18, a2
v_accvgpr_read_b32 v19, a3
.endm

; Checkpoint 3: FP16 matrix
clear_results
mfma_inputs v_mfma_f32_16x16x16_f16, 0x38003c00, 0x34004000
checkpoint 3

; Checkpoint 4: BF16 matrix
clear_results
mfma_inputs v_mfma_f32_16x16x16_bf16, 0x3f003f80, 0x3e804000
checkpoint 4

; Checkpoint 5: FP8 matrix
clear_results
mfma_inputs v_mfma_f32_16x16x32_fp8_fp8, 0x40404040, 0x38384040
checkpoint 5

.include "scalar_math.inc"

; Checkpoint 6: cts_math_f32
clear_results
gh_math_f32 vcc, 942
checkpoint 6

; Checkpoint 7: cts_math_f64
clear_results
gh_math_f64 vcc, 942
checkpoint 7

; Checkpoint 8: cts_math_f16
clear_results
gh_math_f16 vcc, 942
checkpoint 8

; Checkpoint 9: cts_dot2
clear_results
gh_dot2 vcc, 942
checkpoint 9

; Checkpoint 10: cts_ldexp_f32_f16
clear_results
gh_ldexp_f32_f16 vcc
checkpoint 10

; Checkpoint 11: cts_ldexp_f64
clear_results
gh_ldexp_f64 vcc
checkpoint 11

clear_results
gh_classify vcc, 942, 64
checkpoint 12

clear_results
gh_float_reduce vcc, 942, 64
checkpoint 13

s_waitcnt 0
s_endpgm
.Lend:
.size guitar_hero_cdna3, .Lend-guitar_hero_cdna3
.rodata
.p2align 6
.amdhsa_kernel guitar_hero_cdna3
  .amdhsa_group_segment_fixed_size 0
  .amdhsa_private_segment_fixed_size 0
  .amdhsa_kernarg_size 40
  .amdhsa_user_sgpr_count 2
  .amdhsa_user_sgpr_kernarg_segment_ptr 1
  .amdhsa_system_sgpr_workgroup_id_x 1
  .amdhsa_system_vgpr_workitem_id 0
  .amdhsa_next_free_vgpr 72
  .amdhsa_accum_offset 68
  .amdhsa_next_free_sgpr 80
  .amdhsa_reserve_vcc 1
  .amdhsa_ieee_mode 1
  .amdhsa_dx10_clamp 1
  .amdhsa_float_round_mode_32 0
  .amdhsa_float_round_mode_16_64 0
  .amdhsa_float_denorm_mode_32 3
  .amdhsa_float_denorm_mode_16_64 3
.end_amdhsa_kernel
.amdgpu_metadata
---
amdhsa.version: [1, 2]
amdhsa.target: amdgcn-amd-amdhsa--gfx942
amdhsa.kernels:
  - .name: guitar_hero_cdna3
    .symbol: guitar_hero_cdna3.kd
    .kernarg_segment_size: 40
    .kernarg_segment_align: 8
    .group_segment_fixed_size: 0
    .private_segment_fixed_size: 0
    .wavefront_size: 64
    .sgpr_count: 80
    .vgpr_count: 68
    .agpr_count: 4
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
