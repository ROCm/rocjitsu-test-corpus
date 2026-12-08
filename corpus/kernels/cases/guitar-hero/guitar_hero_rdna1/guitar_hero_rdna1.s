; Shared RDNA1 instruction sweep, 64 work-items per independent workgroup.
; v0 is the work-item id. v16:v31 are checkpoint data, v60:v61 rolling hashes.
; s4:s5 are this group's output and s6:s7 the optional raw trace buffer.
.ifndef GH_WAVE64
.error "GH_WAVE64 must select a strict wave mode"
.endif
.ifndef GH_GFX_TARGET
.error "GH_GFX_TARGET must identify the code object"
.endif
.ifndef GH_RDNA1_DOT
.error "GH_RDNA1_DOT must select the verified instruction subset"
.endif
.if (GH_RDNA1_DOT == 0) != (GH_GFX_TARGET == 1010)
.error "dot-product support disagrees with the selected target"
.endif
.if GH_GFX_TARGET == 1010
.amdgcn_target "amdgcn-amd-amdhsa--gfx1010"
.elseif GH_GFX_TARGET == 1011
.amdgcn_target "amdgcn-amd-amdhsa--gfx1011"
.elseif GH_GFX_TARGET == 1012
.amdgcn_target "amdgcn-amd-amdhsa--gfx1012"
.else
.error "unsupported RDNA1 target"
.endif
.amdhsa_code_object_version 6
.set GH_CHECKPOINT_COUNT, 26 + GH_RDNA1_DOT*9
.set GH_WAVE_SIZE, 32 + GH_WAVE64*32

.macro clear_results
.irp r,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
v_mov_b32 v\r, 0
.endr
.endm
.macro fold_results
.irp r,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
v_xor_b32 v60, v60, v\r
v_mul_lo_u32 v60, 0x01000193, v60
v_alignbit_b32 v61, v61, v61, 27
v_add_nc_u32 v61, v61, v\r
v_xor_b32 v61, 0x9e3779b9, v61
.endr
.endm
.macro checkpoint id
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
v_add_nc_u32 v62, 512*\id, v62
global_store_dwordx2 v62, v[60:61], s[4:5]
s_cmp_eq_u32 s11, \id+1
s_cbranch_scc0 .Lcontinue\@
s_waitcnt_vscnt null, 0
s_endpgm
.Lcontinue\@:
.endm

.text
.if GH_WAVE64
.protected guitar_hero_rdna1_wave64
.globl guitar_hero_rdna1_wave64
.type guitar_hero_rdna1_wave64,@function
.p2align 8
guitar_hero_rdna1_wave64:
.else
.protected guitar_hero_rdna1_wave32
.globl guitar_hero_rdna1_wave32
.type guitar_hero_rdna1_wave32,@function
.p2align 8
guitar_hero_rdna1_wave32:
.endif
s_load_dwordx4 s[4:7], s[0:1], 0
s_load_dwordx2 s[8:9], s[0:1], 16
s_load_dword s11, s[0:1], 24
s_load_dwordx2 s[20:21], s[0:1], 32
s_waitcnt lgkmcnt(0)
s_mul_i32 s12, s2, GH_CHECKPOINT_COUNT*512
s_add_u32 s4, s4, s12
s_addc_u32 s5, s5, 0
s_mul_i32 s12, s2, 4096
s_add_u32 s20, s20, s12
s_addc_u32 s21, s21, 0
v_mul_lo_u32 v1, 0x2c9277b5, v0
v_xor_b32 v1, s8, v1
v_bfrev_b32 v2, v1
v_and_b32 v3, GH_WAVE_SIZE-1, v0
v_cvt_f32_u32 v4, v3
v_mad_f32 v4, v4, 0.25, -2.0
v_add_f32 v5, |v4|, 1.0
v_mul_f32 v6, 0.0625, v4
v_mov_b32 v60, 0x811c9dc5
v_mov_b32 v61, 0x243f6a88

clear_results
v_add_nc_u32 v16, v1, v2
v_sub_nc_u32 v17, v1, v2
v_subrev_nc_u32 v18, v1, v2
v_add3_u32 v19, v1, v2, v0
v_min_i32 v20, v1, v2
v_max_i32 v21, v1, v2
v_min_u32 v22, v1, v2
v_max_u32 v23, v1, v2
v_med3_i32 v24, v1, v2, v0
v_med3_u32 v25, v1, v2, v0
checkpoint 0

clear_results
v_and_b32 v16, v1, v2
v_or_b32 v17, v1, v2
v_xor_b32 v18, v1, v2
v_not_b32 v19, v1
v_bfrev_b32 v20, v1
v_bcnt_u32_b32 v21, v1, v0
v_ffbh_u32 v22, v1
v_ffbl_b32 v23, v1
v_bfm_b32 v24, v0, 7
v_bfi_b32 v25, v1, v2, v0
checkpoint 1

clear_results
v_and_b32 v8, 31, v0
v_lshlrev_b32 v16, v8, v1
v_lshrrev_b32 v17, v8, v1
v_ashrrev_i32 v18, v8, v1
v_lshl_or_b32 v19, v1, v8, v2
v_and_or_b32 v20, v1, v2, v0
v_lshlrev_b64 v[22:23], v8, v[1:2]
v_lshrrev_b64 v[24:25], v8, v[1:2]
v_ashrrev_i64 v[26:27], v8, v[1:2]
checkpoint 2

clear_results
v_mul_lo_u32 v16, v1, v2
v_mul_hi_u32 v17, v1, v2
v_mul_hi_i32 v18, v1, v2
v_mul_i32_i24 v19, v1, v2
v_mul_u32_u24 v20, v1, v2
v_mad_i32_i24 v21, v1, v2, v0
v_mad_u32_u24 v22, v1, v2, v0
.if GH_WAVE64
v_mad_u64_u32 v[24:25], vcc, v1, v2, v[1:2]
.else
v_mad_u64_u32 v[24:25], vcc_lo, v1, v2, v[1:2]
.endif
.if GH_WAVE64
v_mad_i64_i32 v[26:27], vcc, v1, v2, v[1:2]
.else
v_mad_i64_i32 v[26:27], vcc_lo, v1, v2, v[1:2]
.endif
checkpoint 3

clear_results
v_and_b32 v8, 15, v0
v_bfe_u32 v16, v1, v8, 8
v_bfe_i32 v17, v1, v8, 8
v_alignbit_b32 v18, v1, v2, v8
v_alignbyte_b32 v19, v1, v2, v8
v_cvt_pk_u8_f32 v20, v5, v1, 0
v_cvt_pk_i16_i32 v21, v1, v2
v_cvt_pk_u16_u32 v22, v1, v2
checkpoint 4

clear_results
.if GH_WAVE64
v_cmp_lt_i32 vcc, v1, v2
.else
v_cmp_lt_i32 vcc_lo, v1, v2
.endif
s_nop 1
.if GH_WAVE64
v_cndmask_b32 v16, v1, v2, vcc
.else
v_cndmask_b32 v16, v1, v2, vcc_lo
.endif
.if GH_WAVE64
v_cmp_eq_u32 vcc, 0, v0
.else
v_cmp_eq_u32 vcc_lo, 0, v0
.endif
s_nop 1
.if GH_WAVE64
v_cndmask_b32 v17, v1, v2, vcc
.else
v_cndmask_b32 v17, v1, v2, vcc_lo
.endif
.if GH_WAVE64
v_cmp_gt_f32 vcc, v4, 0
.else
v_cmp_gt_f32 vcc_lo, v4, 0
.endif
s_nop 1
.if GH_WAVE64
v_cndmask_b32 v18, v4, v5, vcc
.else
v_cndmask_b32 v18, v4, v5, vcc_lo
.endif
v_mov_b32 v19, vcc_lo
.if GH_WAVE64
v_mov_b32 v20, vcc_hi
.endif
checkpoint 5

clear_results
v_add_f32 v16, v4, v5
v_sub_f32 v17, v4, v5
v_subrev_f32 v18, v4, v5
v_mul_f32 v19, v4, v5
v_fma_f32 v20, v4, v5, v6
v_mad_f32 v21, v4, v5, v6
v_min_f32 v22, v4, v5
v_max_f32 v23, v4, v5
v_med3_f32 v24, v4, v5, v6
v_floor_f32 v25, v4
v_ceil_f32 v26, v4
v_trunc_f32 v27, v4
v_rndne_f32 v28, v4
v_fract_f32 v29, v4
checkpoint 6

clear_results
v_rcp_f32 v16, v5
v_rsq_f32 v17, v5
v_sqrt_f32 v18, v5
v_exp_f32 v19, v6
v_log_f32 v20, v5
v_sin_f32 v21, v6
v_cos_f32 v22, v6
v_ldexp_f32 v23, v4, v0
v_frexp_exp_i32_f32 v24, v5
v_frexp_mant_f32 v25, v5
checkpoint 7

clear_results
v_cvt_f16_f32 v8, v4
v_cvt_f16_f32 v9, v5
v_cvt_f16_f32 v10, v6
v_add_f16 v16, v8, v9
v_sub_f16 v17, v8, v9
v_mul_f16 v18, v8, v9
v_fma_f16 v19, v8, v9, v10
v_min_f16 v20, v8, v9
v_max_f16 v21, v8, v9
v_rcp_f16 v22, v9
v_rsq_f16 v23, v9
v_sqrt_f16 v24, v9
v_floor_f16 v25, v8
v_ceil_f16 v26, v8
v_trunc_f16 v27, v8
v_rndne_f16 v28, v8
checkpoint 8

clear_results
v_cvt_pkrtz_f16_f32 v8, v4, v5
v_cvt_pkrtz_f16_f32 v9, v5, v6
v_pk_add_f16 v16, v8, v9
v_pk_mul_f16 v17, v8, v9
v_pk_fma_f16 v18, v8, v9, v8
v_pk_min_f16 v19, v8, v9
v_pk_max_f16 v20, v8, v9
v_pk_add_i16 v21, v1, v2
v_pk_sub_u16 v22, v1, v2
v_pk_mul_lo_u16 v23, v1, v2
v_pk_min_i16 v24, v1, v2
v_pk_max_u16 v25, v1, v2
checkpoint 9

clear_results
v_cvt_i32_f32 v16, v4
v_cvt_u32_f32 v17, v5
v_cvt_f32_i32 v18, v1
v_cvt_f32_u32 v19, v2
v_cvt_f32_f16 v20, v8
v_cvt_off_f32_i4 v21, v1
v_cvt_f32_ubyte0 v22, v1
v_cvt_f32_ubyte1 v23, v1
v_cvt_f32_ubyte2 v24, v1
v_cvt_f32_ubyte3 v25, v1
checkpoint 10

clear_results
v_cvt_f64_f32 v[8:9], v4
v_cvt_f64_f32 v[10:11], v5
v_add_f64 v[16:17], v[8:9], v[10:11]
v_mul_f64 v[18:19], v[8:9], v[10:11]
v_fma_f64 v[20:21], v[8:9], v[10:11], v[8:9]
v_min_f64 v[22:23], v[8:9], v[10:11]
v_max_f64 v[24:25], v[8:9], v[10:11]
v_cvt_f32_f64 v26, v[10:11]
v_cvt_i32_f64 v27, v[8:9]
checkpoint 11

clear_results
s_add_u32 s12, s8, 7
v_mov_b32 v16, s12
s_sub_u32 s12, s8, 7
v_mov_b32 v17, s12
s_mul_i32 s12, s8, 31
v_mov_b32 v18, s12
s_mul_hi_u32 s12, s8, 0x76543210
v_mov_b32 v19, s12
s_min_i32 s12, s8, -1
v_mov_b32 v20, s12
s_max_u32 s12, s8, 0x12345678
v_mov_b32 v21, s12
s_abs_i32 s12, s8
v_mov_b32 v22, s12
checkpoint 12

clear_results
s_brev_b32 s12, s8
v_mov_b32 v16, s12
s_bcnt1_i32_b32 s12, s8
v_mov_b32 v17, s12
s_ff1_i32_b32 s12, s8
v_mov_b32 v18, s12
s_flbit_i32_b32 s12, s8
v_mov_b32 v19, s12
s_bfe_u32 s12, s8, 0x00080004
v_mov_b32 v20, s12
s_bfe_i32 s12, s8, 0x00080004
v_mov_b32 v21, s12
s_lshl_b32 s12, s8, 11
v_mov_b32 v22, s12
s_lshr_b32 s12, s8, 11
v_mov_b32 v23, s12
s_ashr_i32 s12, s8, 11
v_mov_b32 v24, s12
checkpoint 13

clear_results
.if GH_WAVE64
v_add_co_u32 v16, vcc, v1, v2
.else
v_add_co_u32 v16, vcc_lo, v1, v2
.endif
.if GH_WAVE64
v_add_co_ci_u32 v17, vcc, v1, v2, vcc
.else
v_add_co_ci_u32 v17, vcc_lo, v1, v2, vcc_lo
.endif
.if GH_WAVE64
v_sub_co_u32 v18, vcc, v1, v2
.else
v_sub_co_u32 v18, vcc_lo, v1, v2
.endif
.if GH_WAVE64
v_sub_co_ci_u32 v19, vcc, v1, v2, vcc
.else
v_sub_co_ci_u32 v19, vcc_lo, v1, v2, vcc_lo
.endif
v_mov_b32 v20, vcc_lo
.if GH_WAVE64
v_mov_b32 v21, vcc_hi
.endif
checkpoint 14

; Reuse the corpus lane-read and DS-permutation probes with the GFX10 wait path.
.include "cross_lane.inc"
.if GH_WAVE64
gh_xlane_read_lanes GH_GFX_TARGET, GH_WAVE_SIZE, vcc
.else
gh_xlane_read_lanes GH_GFX_TARGET, GH_WAVE_SIZE, vcc_lo
.endif
checkpoint 15

clear_results
ds_swizzle_b32 v16, v1 offset:0x001f
ds_swizzle_b32 v17, v1 offset:0x041f
ds_swizzle_b32 v18, v1 offset:0x081f
ds_swizzle_b32 v19, v1 offset:0x101f
ds_swizzle_b32 v20, v1 offset:0x8000
ds_swizzle_b32 v21, v1 offset:0x80b1
s_waitcnt lgkmcnt(0)
checkpoint 16

clear_results
v_mov_b32_dpp v16, v1 quad_perm:[1,0,3,2] row_mask:0xf bank_mask:0xf
v_mov_b32_dpp v17, v1 row_shl:1 row_mask:0xf bank_mask:0xf
v_mov_b32_dpp v18, v1 row_ror:1 row_mask:0xf bank_mask:0xf
v_mov_b32_dpp v19, v1 row_mirror row_mask:0xf bank_mask:0xf
v_mov_b32_dpp v20, v1 dpp8:[1,0,3,2,5,4,7,6]
checkpoint 17

clear_results
s_mov_b32 s12, 0x76543210
s_mov_b32 s13, 0xfedcba98
v_permlane16_b32 v16, v1, s12, s13
v_permlanex16_b32 v17, v1, s12, s13
v_permlane16_b32 v18, v2, s12, s13
checkpoint 18

clear_results
v_lshlrev_b32 v8, 2, v0
ds_write_b32 v8, v1
s_waitcnt lgkmcnt(0)
s_barrier
ds_read_b32 v16, v8
ds_read_u16 v17, v8
ds_read_i16 v18, v8
ds_read_u8 v19, v8
ds_read_i8 v20, v8
s_waitcnt lgkmcnt(0)
checkpoint 19

clear_results
global_store_dword v8, v2, s[20:21]
s_waitcnt_vscnt null, 0
global_load_dword v16, v8, s[20:21]
global_load_ushort v17, v8, s[20:21]
global_load_sshort v18, v8, s[20:21]
global_load_ubyte v19, v8, s[20:21]
global_load_sbyte v20, v8, s[20:21]
s_waitcnt vmcnt(0)
checkpoint 20

clear_results
v_mov_b32 v16, 3
global_atomic_add v16, v8, v16, s[20:21] glc
s_waitcnt vmcnt(0)
global_load_dword v17, v8, s[20:21]
s_waitcnt vmcnt(0)
checkpoint 21

clear_results
v_mov_b32 v9, 5
ds_add_rtn_u32 v16, v8, v9
s_waitcnt lgkmcnt(0)
ds_read_b32 v17, v8
s_waitcnt lgkmcnt(0)
checkpoint 22

clear_results
v_and_b32 v8, 1, v0
.if GH_WAVE64
v_cmp_eq_u32 vcc, v8, 0
.else
v_cmp_eq_u32 vcc_lo, v8, 0
.endif
.if GH_WAVE64
s_and_saveexec_b64 s[16:17], vcc
.else
s_and_saveexec_b32 s16, vcc_lo
.endif
v_add_nc_u32 v16, v1, 1
v_xor_b32 v17, v1, v2
.if GH_WAVE64
s_mov_b64 exec, s[16:17]
.else
s_mov_b32 exec_lo, s16
.endif
checkpoint 23

clear_results
s_mov_b32 s12, 4
.Lloop:
v_add_nc_u32 v16, v16, v1
v_xor_b32 v17, v17, v2
s_sub_u32 s12, s12, 1
s_cbranch_scc1 .Lloop
checkpoint 24

clear_results
.if GH_WAVE64
v_cmp_class_f32 vcc, v4, 0x3ff
.else
v_cmp_class_f32 vcc_lo, v4, 0x3ff
.endif
v_mov_b32 v16, vcc_lo
.if GH_WAVE64
v_mov_b32 v17, vcc_hi
.endif
.if GH_WAVE64
v_cmp_class_f16 vcc, v8, 0x3ff
.else
v_cmp_class_f16 vcc_lo, v8, 0x3ff
.endif
v_mov_b32 v18, vcc_lo
.if GH_WAVE64
v_mov_b32 v19, vcc_hi
.endif
.if GH_WAVE64
v_cmp_class_f64 vcc, v[10:11], 0x3ff
.else
v_cmp_class_f64 vcc_lo, v[10:11], 0x3ff
.endif
v_mov_b32 v20, vcc_lo
.if GH_WAVE64
v_mov_b32 v21, vcc_hi
.endif
checkpoint 25

.if GH_RDNA1_DOT
; The compact and packed dot forms are present on gfx1011 and gfx1012.
; Every checkpoint observes lane-varying inputs and an explicit accumulator.
clear_results
v_cvt_pkrtz_f16_f32 v8, v4, v5
v_cvt_pkrtz_f16_f32 v9, v5, v6
v_dot2_f32_f16 v16, v8, v9, v6
v_dot2_f32_f16 v17, v8, v9, v6 op_sel:[1,0,0] op_sel_hi:[0,1,1]
checkpoint 26

clear_results
v_dot2_i32_i16 v16, v1, v2, v0
v_dot2_i32_i16 v17, v1, v2, v0 clamp
checkpoint 27

clear_results
v_dot2_u32_u16 v16, v1, v2, v0
v_dot2_u32_u16 v17, v1, v2, v0 clamp
checkpoint 28

clear_results
v_dot4_i32_i8 v16, v1, v2, v0
v_dot4_i32_i8 v17, v1, v2, v0 clamp
checkpoint 29

clear_results
v_dot4_u32_u8 v16, v1, v2, v0
v_dot4_u32_u8 v17, v1, v2, v0 clamp
checkpoint 30

clear_results
v_dot8_i32_i4 v16, v1, v2, v0
v_dot8_i32_i4 v17, v1, v2, v0 clamp
checkpoint 31

clear_results
v_dot8_u32_u4 v16, v1, v2, v0
v_dot8_u32_u4 v17, v1, v2, v0 clamp
checkpoint 32

clear_results
v_mov_b32 v16, v6
v_mov_b32 v17, v6
v_dot2c_f32_f16 v16, v8, v9
v_dot2c_f32_f16 v17, v8, v9 row_shl:1 row_mask:0xf bank_mask:0xf
checkpoint 33

clear_results
v_mov_b32 v16, v0
v_mov_b32 v17, v0
v_dot4c_i32_i8 v16, v1, v2
v_dot4c_i32_i8 v17, v1, v2 dpp8:[1,0,3,2,5,4,7,6]
checkpoint 34
.endif

s_waitcnt_vscnt null, 0
s_endpgm
.Lend:
.if GH_WAVE64
.size guitar_hero_rdna1_wave64, .Lend-guitar_hero_rdna1_wave64
.else
.size guitar_hero_rdna1_wave32, .Lend-guitar_hero_rdna1_wave32
.endif
.rodata
.p2align 6
.macro gh_kernel name
.amdhsa_kernel \name
  .amdhsa_group_segment_fixed_size 256
  .amdhsa_private_segment_fixed_size 0
  .amdhsa_kernarg_size 40
  .amdhsa_user_sgpr_count 2
  .amdhsa_user_sgpr_kernarg_segment_ptr 1
  .amdhsa_wavefront_size32 1-GH_WAVE64
  .amdhsa_system_sgpr_workgroup_id_x 1
  .amdhsa_system_vgpr_workitem_id 0
  .amdhsa_next_free_vgpr 64
  .amdhsa_next_free_sgpr 24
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
.endm
.if GH_WAVE64
gh_kernel guitar_hero_rdna1_wave64
.else
gh_kernel guitar_hero_rdna1_wave32
.endif
.macro gh_metadata name, target, wave
.amdgpu_metadata
---
amdhsa.version: [1, 2]
amdhsa.target: amdgcn-amd-amdhsa--\target
amdhsa.kernels:
  - .name: \name
    .symbol: \name\().kd
    .kernarg_segment_size: 40
    .kernarg_segment_align: 8
    .group_segment_fixed_size: 256
    .private_segment_fixed_size: 0
    .wavefront_size: \wave
    .sgpr_count: 24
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

.macro gh_target_metadata target
.if GH_WAVE64
gh_metadata guitar_hero_rdna1_wave64, \target, 64
.else
gh_metadata guitar_hero_rdna1_wave32, \target, 32
.endif
.endm

.if GH_GFX_TARGET == 1010
gh_target_metadata gfx1010
.elseif GH_GFX_TARGET == 1011
gh_target_metadata gfx1011
.else
gh_target_metadata gfx1012
.endif
