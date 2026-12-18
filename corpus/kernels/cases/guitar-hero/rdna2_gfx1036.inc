; Each workgroup covers 64 work-items in two Wave32s or one Wave64.
; Use the local id for output offsets and the lane id for permutations.
; GFX10 uses the dword spelling for the same checkpoint stores.
.macro global_store_b128 addr, data, base, offset:vararg
global_store_dwordx4 \addr, \data, \base \offset
.endm
.macro global_store_b64 addr, data, base
global_store_dwordx2 \addr, \data, \base
.endm
.include "rdna3_checkpoint.inc"
.include "cross_lane.inc"
.macro gh_gfx1036 wave, cc
s_load_dwordx4 s[4:7], s[0:1], 0
s_load_dwordx2 s[8:9], s[0:1], 16
s_load_dword s11, s[0:1], 24
s_waitcnt lgkmcnt(0)
s_mul_i32 s12, s2, 6144
s_add_u32 s4, s4, s12
s_addc_u32 s5, s5, 0
v_mov_b32 v60, 0x811c9dc5
v_mov_b32 v61, 0x243f6a88
v_and_b32 v3, \wave-1, v0
v_mul_lo_u32 v1, 0x9e3779b9, v0
v_xor_b32 v1, s8, v1
v_bfrev_b32 v2, v1

clear_results
v_add_nc_u32 v16, v1, v2
v_sub_nc_u32 v17, v1, v2
v_mul_lo_u32 v18, v1, v2
v_mul_hi_u32 v19, v1, v2
v_mul_hi_i32 v20, v1, v2
v_mad_u32_u24 v21, v1, v2, v0
v_mad_i32_i24 v22, v1, v2, v0
v_max_i32 v23, v1, v2
v_min_u32 v24, v1, v2
v_med3_i32 v25, v1, v2, v0
checkpoint 0

clear_results
v_lshlrev_b32 v16, v3, v1
v_lshrrev_b32 v17, v3, v1
v_ashrrev_i32 v18, v3, v1
v_alignbit_b32 v19, v1, v2, v3
v_bfe_i32 v20, v1, v3, 8
v_bfe_u32 v21, v1, v3, 8
v_bfi_b32 v22, v1, v2, v0
v_bcnt_u32_b32 v23, v1, v0
v_ffbh_u32 v24, v1
v_ffbl_b32 v25, v2
v_perm_b32 v26, v1, v2, 0x07020500
checkpoint 1

clear_results
v_dot2_i32_i16 v16, v1, v2, v0
v_dot2_u32_u16 v17, v1, v2, v0
v_dot4_i32_i8 v18, v1, v2, v0
v_dot4_u32_u8 v19, v1, v2, v0
v_dot8_i32_i4 v20, v1, v2, v0
v_dot8_u32_u4 v21, v1, v2, v0
v_dot4_i32_i8 v22, v1, v2, v1 clamp
v_dot8_u32_u4 v23, v1, v2, v2 clamp
checkpoint 2

clear_results
v_pk_add_i16 v16, v1, v2
v_pk_sub_u16 v17, v1, v2 clamp
v_pk_mul_lo_u16 v18, v1, v2
v_pk_min_i16 v19, v1, v2
v_pk_max_u16 v20, v1, v2
v_pk_mad_i16 v21, v1, v2, v0
v_pk_lshlrev_b16 v22, v1, v2
v_pk_ashrrev_i16 v23, v1, v2
checkpoint 3

; Finite dyadic operands keep the FP checkpoints reproducible.
clear_results
v_sub_nc_u32 v4, v0, 31
v_cvt_f32_i32 v4, v4
v_mul_f32 v4, 0.25, v4
v_cvt_f32_u32 v5, v3
v_add_f32 v5, 0.5, v5
v_add_f32 v16, v4, v5
v_sub_f32 v17, v4, v5
v_mul_f32 v18, v4, v5
v_fma_f32 v19, v4, v5, v4
v_rndne_f32 v20, v4
v_trunc_f32 v21, v4
v_floor_f32 v22, v4
v_ceil_f32 v23, v4
v_fract_f32 v24, v4
v_med3_f32 v25, v4, v5, 0
checkpoint 4

clear_results
v_cvt_pkrtz_f16_f32 v6, v4, v5
v_cvt_pkrtz_f16_f32 v7, v5, v4
v_pk_add_f16 v16, v6, v7
v_pk_mul_f16 v17, v6, v7
v_pk_fma_f16 v18, v6, v7, v6
v_dot2_f32_f16 v19, v6, v7, v4
v_cvt_f32_f16 v20, v6
v_cvt_f64_f32 v[22:23], v4
v_mul_f64 v[24:25], v[22:23], v[22:23]
v_fma_f64 v[26:27], v[22:23], v[24:25], v[22:23]
checkpoint 5

clear_results
v_cmp_lt_i32 \cc, v1, v2
v_cndmask_b32 v16, v1, v2, \cc
v_cmp_lt_u32 \cc, v1, v2
v_cndmask_b32 v17, v1, v2, \cc
v_cmp_lt_f32 \cc, v4, v5
v_cndmask_b32 v18, v6, v7, \cc
v_mbcnt_lo_u32_b32 v19, -1, 0
.if \wave == 64
v_mbcnt_hi_u32_b32 v19, -1, v19
.endif
checkpoint 6

clear_results
v_and_b32 v8, 1, v3
v_cmp_eq_u32 \cc, 0, v8
.if \wave == 64
s_and_saveexec_b64 s[14:15], vcc
.else
s_and_saveexec_b32 s14, vcc_lo
.endif
v_mov_b32 v16, v1
v_add_nc_u32 v17, v2, v3
.if \wave == 64
s_mov_b64 exec, s[14:15]
.else
s_mov_b32 exec_lo, s14
.endif
checkpoint 7

gh_xlane_read_lanes 1036, \wave, \cc
checkpoint 8

clear_results
ds_swizzle_b32 v16, v1 offset:0x041f
ds_swizzle_b32 v17, v2 offset:0x80b1
ds_swizzle_b32 v18, v1 offset:0x101f
s_waitcnt lgkmcnt(0)
checkpoint 9

clear_results
v_mov_b32_dpp v16, v1 quad_perm:[3,2,1,0] row_mask:0xf bank_mask:0xf
v_mov_b32_dpp v17, v2 row_shr:1 row_mask:0xf bank_mask:0xf bound_ctrl:0
v_mov_b32_dpp v18, v1 row_mirror row_mask:0x5 bank_mask:0xf
v_mov_b32_dpp v19, v1 dpp8:[7,6,5,4,3,2,1,0]
checkpoint 10

; Exchange values between the halves of a workgroup, including across
; Wave32s. Every lane writes one distinct dword before the barrier.
clear_results
v_lshlrev_b32 v8, 2, v0
ds_write_b32 v8, v1
s_waitcnt lgkmcnt(0)
s_barrier
v_xor_b32 v9, 128, v8
ds_read_b32 v16, v9
ds_read_b32 v17, v8
s_waitcnt lgkmcnt(0)
checkpoint 11
s_waitcnt_vscnt null, 0
s_endpgm
.endm
