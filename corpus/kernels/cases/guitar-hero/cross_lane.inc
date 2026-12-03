.macro gh_xlane_wait gfx
.if \gfx == 1201 || \gfx == 1250
s_wait_dscnt 0
.else
s_waitcnt lgkmcnt(0)
.endif
.endm

.macro gh_xlane_read_lanes gfx, wave, carry
clear_results
v_mov_b32 v8, -99
v_mad_i32_i24 v8, v3, 7, v8
v_cvt_f32_i32 v8, v8
.if \gfx == 950
s_nop 1
.endif
v_readlane_b32 s13, v8, 0
.if \gfx == 1201
s_wait_alu 0xf1ff
.elseif \gfx == 950
s_nop 1
.endif
v_mov_b32 v16, s13
v_readlane_b32 s13, v8, 17
.if \gfx == 1201
s_wait_alu 0xf1ff
.elseif \gfx == 950
s_nop 1
.endif
v_mov_b32 v17, s13
v_readfirstlane_b32 s13, v8
.if \gfx == 1201
s_wait_alu 0xf1ff
.elseif \gfx == 950
s_nop 1
.endif
v_mov_b32 v18, s13
.if \wave == 64
v_readlane_b32 s13, v8, 48
.if \gfx == 1201
s_wait_alu 0xf1ff
.elseif \gfx == 950
s_nop 1
.endif
v_mov_b32 v19, s13
.endif
.set .Ldst\@, 20
.irp distance,1,16,31,32
.if \wave == 64 || \distance < 31
v_xor_b32 v9, \distance, v3
v_lshlrev_b32 v9, 2, v9
ds_bpermute_b32 v[.Ldst\@], v9, v8
ds_permute_b32 v[.Ldst\@+1], v9, v8
.set .Ldst\@, .Ldst\@+2
.endif
.endr
gh_xlane_wait \gfx
v_and_b32 v9, 1, v3
v_cmp_eq_u32 \carry, v9, 0
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
.if \gfx == 1100 && \wave == 64
s_waitcnt_depctr 0xfffd
.endif
v_mov_b32 v30, vcc_lo
.if \wave == 64
v_mov_b32 v31, vcc_hi
.endif
.endm

.macro gh_xlane_swizzle gfx
clear_results
ds_swizzle_b32 v16, v8 offset:0x001f
ds_swizzle_b32 v17, v8 offset:0x041f
ds_swizzle_b32 v18, v8 offset:0x081f
ds_swizzle_b32 v19, v8 offset:0x101f
ds_swizzle_b32 v20, v8 offset:0x8000
ds_swizzle_b32 v21, v8 offset:0x80b1
gh_xlane_wait \gfx
v_mov_b32_dpp v22, v8 quad_perm:[0,1,2,3] row_mask:0xf bank_mask:0xf bound_ctrl:0
v_add_f32 v23, 1000.0, v8
v_mov_b32_dpp v23, v8 quad_perm:[1,0,3,2] row_mask:0x5 bank_mask:0xf bound_ctrl:0
.if \gfx != 950
v_mov_b32_dpp v24, v8 dpp8:[0,1,2,3,4,5,6,7]
v_cvt_f32_u32 v25, v3
.endif
.if \gfx != 950
v_permlane64_b32 v25, v25
.endif
.endm

.macro gh_xlane_quarter_word dst, src, gfx, wave, carry, high
v_and_b32 v9, 15, v3
.if \wave == 64 && \high && \gfx != 1100
v_or_b32 v9, 32, v9
.endif
v_lshlrev_b32 v9, 2, v9
.if \wave == 64 && \gfx == 1100
; GFX11 DS routing operates within each 32-lane half. Swap the
; halves for lanes whose source is in the other half.
v_and_b32 v11, 32, v3
v_permlane64_b32 v12, \src
v_cmp_eq_u32 \carry, \high*32, v11
s_waitcnt_depctr 0xfffd
v_cndmask_b32 v12, v12, \src, \carry
ds_bpermute_b32 \dst, v9, v12
.else
ds_bpermute_b32 \dst, v9, \src
.endif
.endm

.macro gh_xlane_quarters gfx, wave, carry
clear_results
v_mov_b32 v10, -195
v_mad_i32_i24 v10, v3, 11, v10
v_cvt_f32_i32 v14, v10
v_cvt_f64_i32 v[12:13], v10
v_mov_b32 v6, v12
v_mov_b32 v7, v13
gh_xlane_quarter_word v16, v14, \gfx, \wave, \carry, 0
gh_xlane_quarter_word v17, v14, \gfx, \wave, \carry, 1
gh_xlane_quarter_word v18, v6, \gfx, \wave, \carry, 0
gh_xlane_quarter_word v19, v7, \gfx, \wave, \carry, 0
gh_xlane_quarter_word v20, v6, \gfx, \wave, \carry, 1
gh_xlane_quarter_word v21, v7, \gfx, \wave, \carry, 1
gh_xlane_wait \gfx
.endm

.macro gh_xlane_permlane gfx, wave
clear_results
.if \gfx == 1201 || \gfx == 1250
v_xor_b32 v9, 1, v3
v_lshlrev_b32 v9, 2, v9
ds_bpermute_fi_b32 v16, v9, v8
.if \wave == 64
v_xor_b32 v9, 32, v3
v_lshlrev_b32 v9, 2, v9
ds_bpermute_fi_b32 v17, v9, v8
.endif
s_wait_dscnt 0
.endif
.if \gfx != 950
s_mov_b32 s12, 0x76543210
s_mov_b32 s13, 0xfedcba98
.if \gfx == 1201
s_wait_alu 0xfffe
.endif
v_permlane16_b32 v18, v8, s12, s13
v_permlanex16_b32 v20, v8, s12, s13
s_mov_b32 s12, 0x67452301
s_mov_b32 s13, 0xefcdab89
.if \gfx == 1201
s_wait_alu 0xfffe
.endif
v_permlane16_b32 v19, v8, s12, s13
v_permlanex16_b32 v21, v8, s12, s13
.endif
.if \gfx == 950 || \gfx == 1250
v_mov_b32 v22, v8
v_add_f32 v23, 1000.0, v8
.if \gfx == 950
s_nop 1
.endif
v_permlane16_swap_b32 v22, v23
.endif
.if \gfx == 950
v_mov_b32 v24, v8
v_add_f32 v25, 2000.0, v8
s_nop 1
v_permlane32_swap_b32 v24, v25
.elseif \gfx == 1250
v_permlane_bcast_b32 v24, v8, 0, 32
v_permlane_down_b32 v25, v8, 1, 32
v_permlane_up_b32 v26, v8, 1, 32
v_permlane_xor_b32 v27, v8, 1, 32
s_mov_b32 s12, 8
s_wait_alu 0xfffe
v_permlane_idx_gen_b32 v28, v3, s12
.endif
.endm
