; gfx942, wave64, one wave per independent workgroup.
; v0=local id, v16:31=checkpoint results, v60:61=rolling digest.
.amdgcn_target "amdgcn-amd-amdhsa--gfx942"
.amdhsa_code_object_version 6
.set GH_GFX9_ALU_HAZARDS, 1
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
s_mul_i32 s12, s68, 31232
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
s_nop 1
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

; Each packed byte is one lane's exact integer MFMA operand.
.macro gh_mfma_f64_operand dst, table:vararg
gh_input_word v8, vcc, v12, \table
v_bfe_i32 v8, v8, v13, 8
v_cvt_f64_i32 \dst, v8
.endm

v_lshrrev_b32 v12, 2, v3
v_and_b32 v13, 3, v3
v_lshlrev_b32 v13, 3, v13

; Original seeded inputs and both NEG settings for the 16x16 MFMA.
clear_results
gh_mfma_f64_operand v[40:41], 0x01fdfffe, 0xff03fe03, 0x03fdfdfe, 0x01fefd01, 0xfd0103fd, 0x03fd0000, 0xfeff03ff, 0x010102ff, 0x0303fffe, 0x01fffffe, 0x00fffffe, 0xfefdfffe, 0xfd0002fe, 0xfd03ff02, 0xfd010003, 0x02fd0001
gh_mfma_f64_operand v[42:43], 0x0000fe00, 0x00fe01ff, 0xffff0202, 0x0101fe02, 0xfe020101, 0x010001ff, 0x020202fe, 0xff00fe02, 0x02feff00, 0xfe0102ff, 0x01fffe00, 0x01ff00ff, 0x02ff0100, 0xfe010200, 0x0100fe02, 0xfefe0201
gh_mfma_f64_operand v[32:33], 0x01040001, 0x0103ff00, 0xfffdfe04, 0xfc0004ff, 0x04fdff04, 0x03fffcfd, 0xfffcfcfc, 0xfe020201, 0x0102ff04, 0xfe04fe03, 0x0401ff04, 0x04040004, 0xfcfd0002, 0x00fc0003, 0x00fe00fe, 0x01fd0401
gh_mfma_f64_operand v[34:35], 0xfdfc0301, 0xfc00fdfc, 0x02fe0202, 0x03fc0200, 0x0201fc04, 0x030201fe, 0x04fd03fc, 0x010201fd, 0x0300fd02, 0x040401fe, 0x00030003, 0xfc010300, 0x03040404, 0x03fd0302, 0xfc04fd02, 0x0002fdfd
gh_mfma_f64_operand v[36:37], 0xfe04fc01, 0xfefc0104, 0x02040104, 0xfd030304, 0xfd04fcfe, 0xfefefd02, 0xfe02fc04, 0xfc0103fd, 0xff000004, 0x040102fc, 0x04fc01fd, 0x01010202, 0xfd0004fd, 0x04fffcff, 0x04fefc03, 0x04fffdfc
gh_mfma_f64_operand v[38:39], 0xfc020302, 0x02fefd03, 0xfcff01fc, 0xfe01fc04, 0x040304fd, 0x010103fe, 0xfefffc03, 0xfcffff00, 0xff000204, 0xff02fe02, 0xff02feff, 0xfdfcfcff, 0x03030403, 0x00fc01ff, 0x0203fffc, 0x03ff01fe
s_nop 1
v_mfma_f64_16x16x4_f64 v[16:23], v[40:41], v[42:43], v[32:39]
v_mfma_f64_16x16x4_f64 v[24:31], v[40:41], v[42:43], v[32:39] neg:[1,0,1]
; The optional trace stores need a longer MFMA result gap than the VALU hash.
s_nop 13
checkpoint 14

; Original seeded inputs and both NEG settings for the 4x4 MFMA.
clear_results
gh_mfma_f64_operand v[40:41], 0x01fdfffe, 0xff03fe03, 0x03fdfdfe, 0x01fefd01, 0xfd0103fd, 0x03fd0000, 0xfeff03ff, 0x010102ff, 0x0303fffe, 0x01fffffe, 0x00fffffe, 0xfefdfffe, 0xfd0002fe, 0xfd03ff02, 0xfd010003, 0x02fd0001
gh_mfma_f64_operand v[42:43], 0x0000fe00, 0xfe020101, 0x02feff00, 0x02ff0100, 0x00fe01ff, 0x010001ff, 0xfe0102ff, 0xfe010200, 0xffff0202, 0x020202fe, 0x01fffe00, 0x0100fe02, 0x0101fe02, 0xff00fe02, 0x01ff00ff, 0xfefe0201
gh_mfma_f64_operand v[32:33], 0x01040001, 0x04fdff04, 0x0102ff04, 0xfcfd0002, 0x0103ff00, 0x03fffcfd, 0xfe04fe03, 0x00fc0003, 0xfffdfe04, 0xfffcfcfc, 0x0401ff04, 0x00fe00fe, 0xfc0004ff, 0xfe020201, 0x04040004, 0x01fd0401
s_nop 1
v_mfma_f64_4x4x4_4b_f64 v[16:17], v[40:41], v[42:43], v[32:33]
v_mfma_f64_4x4x4_4b_f64 v[18:19], v[40:41], v[42:43], v[32:33] neg:[1,0,1]
s_nop 8
checkpoint 15

; Vary every source lane and accumulator register to expose layout changes.
; The values remain exactly representable in FP32 and XF32.
v_add_u32 v8, 1, v3
v_cvt_f32_u32 v8, v8
v_sub_u32 v9, v3, 17
v_cvt_f32_i32 v9, v9
v_xor_b32 v10, 0x15, v3
v_sub_u32 v10, v10, 29
v_cvt_f32_i32 v10, v10
v_sub_u32 v11, 47, v3
v_cvt_f32_i32 v11, v11

.macro gh_mfma_accumulators count
.set .Lmfma_reg\@, 0
.rept \count
v_add_u32 v12, 17*.Lmfma_reg\@, v3
v_sub_u32 v12, v12, 20
v_cvt_f32_i32 v[72+.Lmfma_reg\@], v12
.set .Lmfma_reg\@, .Lmfma_reg\@+1
.endr
.endm

.macro gh_mfma_f32 op, count, a, b
gh_mfma_accumulators \count
s_nop 1
\op v[72:71+\count], \a, \b, v[72:71+\count]
s_nop 8
.endm

.macro gh_mfma_f32_result src, count
clear_results
.set .Lmfma_reg\@, 0
.rept \count
v_mov_b32 v[16+.Lmfma_reg\@], v[\src+.Lmfma_reg\@]
.set .Lmfma_reg\@, .Lmfma_reg\@+1
.endr
.endm

gh_mfma_f32 v_mfma_f32_4x4x1_16b_f32, 4, v8, v10
gh_mfma_f32_result 72, 4
checkpoint 16

gh_mfma_f32 v_mfma_f32_16x16x1_4b_f32, 16, v8, v10
gh_mfma_f32_result 72, 16
checkpoint 17

gh_mfma_f32 v_mfma_f32_16x16x4_f32, 4, v8, v10
gh_mfma_f32_result 72, 4
checkpoint 18

gh_mfma_f32 v_mfma_f32_32x32x1_2b_f32, 32, v8, v10
gh_mfma_f32_result 72, 16
checkpoint 19
gh_mfma_f32_result 88, 16
checkpoint 20

gh_mfma_f32 v_mfma_f32_32x32x2_f32, 16, v8, v10
gh_mfma_f32_result 72, 16
checkpoint 21

gh_mfma_f32 v_mfma_f32_16x16x8_xf32, 4, v[8:9], v[10:11]
gh_mfma_f32_result 72, 4
checkpoint 22

gh_mfma_f32 v_mfma_f32_32x32x4_xf32, 16, v[8:9], v[10:11]
gh_mfma_f32_result 72, 16
checkpoint 23

; Exact lane- and element-dependent values for the packed input formats.
.macro gh_mfma_pair element
v_lshrrev_b32 v12, 3, v3
v_add_u32 v12, v12, v3
v_add_u32 v8, 5*(\element), v12
v_add_u32 v9, 5*(\element+1), v12
v_and_b32 v8, 15, v8
v_and_b32 v9, 15, v9
v_sub_u32 v8, v8, 7
v_sub_u32 v9, v9, 7
v_cvt_f32_i32 v8, v8
v_cvt_f32_i32 v9, v9

v_lshrrev_b32 v12, 2, v3
v_mad_u32_u24 v12, v3, 3, v12
v_add_u32 v10, 7*(\element), v12
v_add_u32 v11, 7*(\element+1), v12
v_and_b32 v10, 15, v10
v_and_b32 v11, 15, v11
v_sub_u32 v10, v10, 8
v_sub_u32 v11, v11, 8
v_cvt_f32_i32 v10, v10
v_cvt_f32_i32 v11, v11
.endm

; Keep both F16 and BF16 encodings of the first four input elements.
.irp pair,0,1
gh_mfma_pair 2*\pair
v_cvt_pkrtz_f16_f32 v[40+\pair], v8, v9
v_cvt_pkrtz_f16_f32 v[42+\pair], v10, v11
v_lshrrev_b32 v8, 16, v8
v_and_b32 v9, 0xffff0000, v9
v_or_b32 v[44+\pair], v8, v9
v_lshrrev_b32 v10, 16, v10
v_and_b32 v11, 0xffff0000, v11
v_or_b32 v[46+\pair], v10, v11
.endr

; gfx942 encodes FP8 and BF8 using the FNUZ forms.
.irp word,0,1
gh_mfma_pair 4*\word
v_cvt_pk_fp8_f32 v[48+\word], v8, v9
v_cvt_pk_fp8_f32 v[50+\word], v10, v11
v_cvt_pk_bf8_f32 v[52+\word], v8, v9
v_cvt_pk_bf8_f32 v[54+\word], v10, v11
gh_mfma_pair 4*\word+2
v_cvt_pk_fp8_f32 v[48+\word], v8, v9 op_sel:[0,0,1]
v_cvt_pk_fp8_f32 v[50+\word], v10, v11 op_sel:[0,0,1]
v_cvt_pk_bf8_f32 v[52+\word], v8, v9 op_sel:[0,0,1]
v_cvt_pk_bf8_f32 v[54+\word], v10, v11 op_sel:[0,0,1]
.endr

gh_mfma_f32 v_mfma_f32_4x4x4_16b_f16, 4, v[40:41], v[42:43]
gh_mfma_f32_result 72, 4
checkpoint 24

gh_mfma_f32 v_mfma_f32_16x16x4_4b_f16, 16, v[40:41], v[42:43]
gh_mfma_f32_result 72, 16
checkpoint 25

gh_mfma_f32 v_mfma_f32_16x16x16_f16, 4, v[40:41], v[42:43]
gh_mfma_f32_result 72, 4
checkpoint 26

gh_mfma_f32 v_mfma_f32_32x32x4_2b_f16, 32, v[40:41], v[42:43]
gh_mfma_f32_result 72, 16
checkpoint 27

gh_mfma_f32_result 88, 16
checkpoint 28

gh_mfma_f32 v_mfma_f32_32x32x8_f16, 16, v[40:41], v[42:43]
gh_mfma_f32_result 72, 16
checkpoint 29

gh_mfma_f32 v_mfma_f32_4x4x4_16b_bf16, 4, v[44:45], v[46:47]
gh_mfma_f32_result 72, 4
checkpoint 30

gh_mfma_f32 v_mfma_f32_16x16x4_4b_bf16, 16, v[44:45], v[46:47]
gh_mfma_f32_result 72, 16
checkpoint 31

gh_mfma_f32 v_mfma_f32_16x16x16_bf16, 4, v[44:45], v[46:47]
gh_mfma_f32_result 72, 4
checkpoint 32

gh_mfma_f32 v_mfma_f32_32x32x4_2b_bf16, 32, v[44:45], v[46:47]
gh_mfma_f32_result 72, 16
checkpoint 33

gh_mfma_f32_result 88, 16
checkpoint 34

gh_mfma_f32 v_mfma_f32_32x32x8_bf16, 16, v[44:45], v[46:47]
gh_mfma_f32_result 72, 16
checkpoint 35

gh_mfma_f32 v_mfma_f32_16x16x32_fp8_fp8, 4, v[48:49], v[50:51]
gh_mfma_f32_result 72, 4
checkpoint 36

gh_mfma_f32 v_mfma_f32_16x16x32_fp8_bf8, 4, v[48:49], v[54:55]
gh_mfma_f32_result 72, 4
checkpoint 37

gh_mfma_f32 v_mfma_f32_16x16x32_bf8_fp8, 4, v[52:53], v[50:51]
gh_mfma_f32_result 72, 4
checkpoint 38

gh_mfma_f32 v_mfma_f32_16x16x32_bf8_bf8, 4, v[52:53], v[54:55]
gh_mfma_f32_result 72, 4
checkpoint 39

gh_mfma_f32 v_mfma_f32_32x32x16_fp8_fp8, 16, v[48:49], v[50:51]
gh_mfma_f32_result 72, 16
checkpoint 40

gh_mfma_f32 v_mfma_f32_32x32x16_fp8_bf8, 16, v[48:49], v[54:55]
gh_mfma_f32_result 72, 16
checkpoint 41

gh_mfma_f32 v_mfma_f32_32x32x16_bf8_fp8, 16, v[52:53], v[50:51]
gh_mfma_f32_result 72, 16
checkpoint 42

gh_mfma_f32 v_mfma_f32_32x32x16_bf8_bf8, 16, v[52:53], v[54:55]
gh_mfma_f32_result 72, 16
checkpoint 43

; Extend the dense B fragments using the same coordinate inputs.
v_mov_b32 v32, v42
v_mov_b32 v33, v43
v_mov_b32 v36, v46
v_mov_b32 v37, v47
.irp pair,0,1
gh_mfma_pair 4+2*\pair
v_cvt_pkrtz_f16_f32 v[34+\pair], v10, v11
v_lshrrev_b32 v10, 16, v10
v_and_b32 v11, 0xffff0000, v11
v_or_b32 v[38+\pair], v10, v11
.endr

v_mov_b32 v56, v50
v_mov_b32 v57, v51
v_mov_b32 v68, v54
v_mov_b32 v69, v55
.irp word,0,1
gh_mfma_pair 8+4*\word
v_cvt_pk_fp8_f32 v[58+\word], v10, v11
v_cvt_pk_bf8_f32 v[70+\word], v10, v11
gh_mfma_pair 10+4*\word
v_cvt_pk_fp8_f32 v[58+\word], v10, v11 op_sel:[0,0,1]
v_cvt_pk_bf8_f32 v[70+\word], v10, v11 op_sel:[0,0,1]
.endr

; Metadata nibbles cover every legal selector pair, with lane-dependent
; rotations so the upper and lower K groups use different pairs.
v_mov_b32 v7, 0xe9c4e9c4
v_mov_b32 v8, 0xd8e4d8e4
v_and_b32 v9, 4, v3
v_cmp_ne_u32 vcc, 0, v9
s_nop 1
v_cndmask_b32 v7, v7, v8, vcc
v_and_b32 v9, 3, v3
v_lshrrev_b32 v10, 4, v3
v_add_u32 v9, v9, v10
v_lshlrev_b32 v9, 2, v9
v_alignbit_b32 v7, v7, v7, v9

.macro gh_smfmac_f32 op, count, a, b
gh_mfma_accumulators \count
s_nop 1
\op v[72:71+\count], \a, \b, v7
s_nop 8
gh_mfma_f32_result 72, \count
.endm

gh_smfmac_f32 v_smfmac_f32_16x16x32_f16, 4, v[40:41], v[32:35]
checkpoint 44

gh_smfmac_f32 v_smfmac_f32_16x16x32_bf16, 4, v[44:45], v[36:39]
checkpoint 45

gh_smfmac_f32 v_smfmac_f32_32x32x16_f16, 16, v[40:41], v[32:35]
checkpoint 46

gh_smfmac_f32 v_smfmac_f32_32x32x16_bf16, 16, v[44:45], v[36:39]
checkpoint 47

gh_smfmac_f32 v_smfmac_f32_16x16x64_fp8_fp8, 4, v[48:49], v[56:59]
checkpoint 48

gh_smfmac_f32 v_smfmac_f32_16x16x64_fp8_bf8, 4, v[48:49], v[68:71]
checkpoint 49

gh_smfmac_f32 v_smfmac_f32_16x16x64_bf8_fp8, 4, v[52:53], v[56:59]
checkpoint 50

gh_smfmac_f32 v_smfmac_f32_16x16x64_bf8_bf8, 4, v[52:53], v[68:71]
checkpoint 51

gh_smfmac_f32 v_smfmac_f32_32x32x32_fp8_fp8, 16, v[48:49], v[56:59]
checkpoint 52

gh_smfmac_f32 v_smfmac_f32_32x32x32_fp8_bf8, 16, v[48:49], v[68:71]
checkpoint 53

gh_smfmac_f32 v_smfmac_f32_32x32x32_bf8_fp8, 16, v[52:53], v[56:59]
checkpoint 54

gh_smfmac_f32 v_smfmac_f32_32x32x32_bf8_bf8, 16, v[52:53], v[68:71]
checkpoint 55

.include "packed_fp16.inc"
gh_pkrtz_pair vcc
checkpoint 56

.include "shared_fp8.inc"
gh_shared_fp8_inputs vcc
gh_shared_fp8_unpack vcc, 1
checkpoint 57
gh_shared_fp8_pack 1
checkpoint 58
gh_shared_fp8_sr 1
checkpoint 59

.include "float_atomics.inc"
gh_float_atomics 942, 64, s68
checkpoint 60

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
  .amdhsa_next_free_vgpr 108
  .amdhsa_accum_offset 104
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
    .vgpr_count: 104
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
