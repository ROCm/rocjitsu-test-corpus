; Integer reduction inputs and operations migrated from the CTS.

.macro gh_reduce_input_plus_one cc
v_add_nc_u32 v8, 1, v3
.endm

.macro gh_reduce_input_signed32 cc
v_sub_nc_u32 v8, v3, 16
.endm

.macro gh_reduce_input_ordered32 cc
v_mul_lo_u32 v8, 17, v3
v_xor_b32 v8, 0x5a, v8
v_and_b32 v8, 0xff, v8
.endm

.macro gh_reduce_input_bits32 cc
v_mul_lo_u32 v8, 37, v3
v_or_b32 v8, 0xffff0000, v8
.endm

.macro gh_reduce_input_add64 cc
v_add_nc_u32 v8, 1, v3
v_mul_lo_u32 v8, 1000003, v8
v_mov_b32 v9, 0
.endm

.macro gh_reduce_input_unordered64 cc
v_xor_b32 v8, 0x12345678, v3
v_xor_b32 v9, 0x5a5a5a5a, v3
.endm

.macro gh_reduce_input_signed64 cc
; Form base = lane * 1000000003 + 17, then select -base for lane % 3 == 0.
v_mul_lo_u32 v8, 1000000003, v3
v_mul_hi_u32 v9, 1000000003, v3
v_add_co_u32 v8, \cc, v8, 17
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.endif
v_add_co_ci_u32 v9, \cc, v9, 0, \cc
v_sub_co_u32 v10, \cc, 0, v8
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.endif
v_sub_co_ci_u32 v11, \cc, 0, v9, \cc
v_mov_b32 v12, 0xcb417800
v_sub_co_u32 v8, \cc, v8, v12
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.endif
v_sub_co_ci_u32 v9, \cc, v9, 2, \cc
; (lane * 43) >> 7 equals lane / 3 for lane IDs below 64.
v_mul_lo_u32 v12, 43, v3
v_lshrrev_b32 v12, 7, v12
v_mul_lo_u32 v12, 3, v12
v_cmp_eq_u32 \cc, v3, v12
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.endif
v_cndmask_b32 v8, v8, v10, \cc
v_cndmask_b32 v9, v9, v11, \cc
.endm

.macro gh_reduce_combine32 cc, op
\op v8, v8, v10
.endm

.macro gh_reduce_add64 cc, op
v_add_co_u32 v8, \cc, v8, v10
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.endif
v_add_co_ci_u32 v9, \cc, v9, v11, \cc
.endm

.macro gh_reduce_compare64 cc, op
\op \cc, v[10:11], v[8:9]
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.endif
v_cndmask_b32 v8, v8, v10, \cc
v_cndmask_b32 v9, v9, v11, \cc
.endm

.macro gh_reduce_bitwise64 cc, op
\op v8, v8, v10
\op v9, v9, v11
.endm

.macro gh_reduce_butterfly wave, cc, input, combine, op, wide=0
\input \cc
.irp distance,1,2,4,8,16,32
.if \distance < \wave
.if \distance == 32
v_permlane64_b32 v10, v8
.if \wide
v_permlane64_b32 v11, v9
.endif
.else
v_xor_b32 v12, \distance, v3
v_and_b32 v12, 15, v12
.if \distance == 16
v_permlanex16_var_b32 v10, v8, v12
.if \wide
v_permlanex16_var_b32 v11, v9, v12
.endif
.else
v_permlane16_var_b32 v10, v8, v12
.if \wide
v_permlane16_var_b32 v11, v9, v12
.endif
.endif
.endif
\combine \cc, \op
.endif
.endr
.endm

.macro gh_reduce_fold wide=0
v_mov_b32 v16, v8
.if \wide
v_mov_b32 v17, v9
.endif
fold_results
.endm

.macro gh_cts_integer_reductions wave, cc
clear_results
; DPP prefix sum within each row, then combine the four or two row tails.
gh_reduce_input_plus_one \cc
.irp distance,1,2,4,8
v_add_nc_u32 v8, v8, v8 row_shr:\distance row_mask:0xf bank_mask:0xf
.endr
s_mov_b32 s75, 0
.irp tail,15,31,47,63
.if \tail < \wave
v_readlane_b32 s74, v8, \tail
s_wait_alu 0xf1ff
s_add_u32 s75, s75, s74
.endif
.endr
s_wait_alu 0xfffe
v_mov_b32 v8, s75
gh_reduce_fold
v_sub_nc_u32 v8, 0, v8
gh_reduce_fold

gh_reduce_butterfly \wave, \cc, gh_reduce_input_plus_one, gh_reduce_combine32, v_add_nc_u32
gh_reduce_fold
v_sub_nc_u32 v8, 0, v8
gh_reduce_fold

.irp op,v_min_u32,v_max_u32
gh_reduce_butterfly \wave, \cc, gh_reduce_input_ordered32, gh_reduce_combine32, \op
gh_reduce_fold
.endr
.irp op,v_and_b32,v_or_b32,v_xor_b32
gh_reduce_butterfly \wave, \cc, gh_reduce_input_bits32, gh_reduce_combine32, \op
gh_reduce_fold
.endr
.irp op,v_add_nc_u32,v_min_i32,v_max_i32
gh_reduce_butterfly \wave, \cc, gh_reduce_input_signed32, gh_reduce_combine32, \op
gh_reduce_fold
.endr

gh_reduce_butterfly \wave, \cc, gh_reduce_input_add64, gh_reduce_add64, v_add_co_u32, 1
gh_reduce_fold 1
v_sub_co_u32 v8, \cc, 0, v8
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.endif
v_sub_co_ci_u32 v9, \cc, 0, v9, \cc
gh_reduce_fold 1
.irp op,v_cmp_lt_u64,v_cmp_gt_u64
gh_reduce_butterfly \wave, \cc, gh_reduce_input_unordered64, gh_reduce_compare64, \op, 1
gh_reduce_fold 1
.endr
.irp op,v_and_b32,v_or_b32,v_xor_b32
gh_reduce_butterfly \wave, \cc, gh_reduce_input_unordered64, gh_reduce_bitwise64, \op, 1
gh_reduce_fold 1
.endr
.irp op,v_cmp_lt_i64,v_cmp_gt_i64
gh_reduce_butterfly \wave, \cc, gh_reduce_input_signed64, gh_reduce_compare64, \op, 1
gh_reduce_fold 1
.endr
.endm
