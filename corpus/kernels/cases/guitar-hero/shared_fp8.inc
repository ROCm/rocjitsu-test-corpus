; The original packed source words also supply the stochastic seeds.
.macro gh_shared_fp8_lane lane, packed, quarters, carry
v_cmp_eq_u32 \carry, \lane, v7
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_mov_b32 v10, \packed
v_cndmask_b32 v8, v8, v10, \carry
v_mov_b32 v10, \quarters
v_cndmask_b32 v9, v9, v10, \carry
.endm

.macro gh_shared_fp8_inputs carry
v_and_b32 v7, 31, v3
v_mov_b32 v8, 0
v_mov_b32 v9, 0
gh_shared_fp8_lane 0, 0xd091bb5c, 100, \carry
gh_shared_fp8_lane 1, 0x22ae9ef6, -70, \carry
gh_shared_fp8_lane 2, 0xe7e1faee, 76, \carry
gh_shared_fp8_lane 3, 0xd5c31f79, 25, \carry
gh_shared_fp8_lane 4, 0x2082352c, 51, \carry
gh_shared_fp8_lane 5, 0xf807b7df, -72, \carry
gh_shared_fp8_lane 6, 0xe9d30005, -83, \carry
gh_shared_fp8_lane 7, 0x3895afe1, 31, \carry
gh_shared_fp8_lane 8, 0xa1e24bba, -52, \carry
gh_shared_fp8_lane 9, 0x4ee4092b, -9, \carry
gh_shared_fp8_lane 10, 0x18f86863, 93, \carry
gh_shared_fp8_lane 11, 0x8c16a625, 58, \carry
gh_shared_fp8_lane 12, 0x474ba8c4, 92, \carry
gh_shared_fp8_lane 13, 0x3039cd1a, -19, \carry
gh_shared_fp8_lane 14, 0x8c006d5f, -23, \carry
gh_shared_fp8_lane 15, 0xfe2d7810, -64, \carry
gh_shared_fp8_lane 16, 0xf51f2ae7, 17, \carry
gh_shared_fp8_lane 17, 0xff1816e4, -78, \carry
gh_shared_fp8_lane 18, 0xf702ef59, 63, \carry
gh_shared_fp8_lane 19, 0xf7badafa, -96, \carry
gh_shared_fp8_lane 20, 0x285954a1, 34, \carry
gh_shared_fp8_lane 21, 0xb9d09511, -15, \carry
gh_shared_fp8_lane 22, 0xf878c4b3, -80, \carry
gh_shared_fp8_lane 23, 0xfb2a0137, -9, \carry
gh_shared_fp8_lane 24, 0xf508e4aa, -94, \carry
gh_shared_fp8_lane 25, 0x1c1fe652, 1, \carry
gh_shared_fp8_lane 26, 0x7c419418, -69, \carry
gh_shared_fp8_lane 27, 0xcc50aa59, -70, \carry
gh_shared_fp8_lane 28, 0xccdf2e5c, -30, \carry
gh_shared_fp8_lane 29, 0x4c0a1f3b, -53, \carry
gh_shared_fp8_lane 30, 0x2452a9dc, 86, \carry
gh_shared_fp8_lane 31, 0x01397d8d, -4, \carry
.endm

.macro gh_fp8_decode_bytes sdwa, e64, dst, fnuz
.irp byte,0,1,2,3
.if \fnuz
\sdwa v[\dst+\byte], v8 src0_sel:BYTE_\byte
.else
\e64 v[\dst+\byte], v8 byte_sel:\byte
.endif
.endr
.endm

.macro gh_shared_fp8_unpack carry, fnuz
clear_results
gh_fp8_decode_bytes v_cvt_f32_fp8_sdwa, v_cvt_f32_fp8_e64, 16, \fnuz
gh_fp8_decode_bytes v_cvt_f32_bf8_sdwa, v_cvt_f32_bf8_e64, 20, \fnuz
.if \fnuz
v_cvt_pk_f32_fp8 v[24:25], v8
v_cvt_pk_f32_fp8_sdwa v[26:27], v8 src0_sel:WORD_1
v_cvt_pk_f32_bf8 v[28:29], v8
v_cvt_pk_f32_bf8_sdwa v[30:31], v8 src0_sel:WORD_1
.else
v_cvt_pk_f32_fp8 v[24:25], v8.l
v_cvt_pk_f32_fp8_e64 v[26:27], v8.h op_sel:[1,0]
v_cvt_pk_f32_bf8 v[28:29], v8.l
v_cvt_pk_f32_bf8_e64 v[30:31], v8.h op_sel:[1,0]
.endif
; The original tests accept any NaN payload in both paths.
v_mov_b32 v10, 0x7fc00000
.irp reg,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
v_cmp_class_f32 \carry, v\reg, 3
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v\reg, v\reg, v10, \carry
.endr
.endm

.macro gh_shared_fp8_pack fnuz
clear_results
v_cvt_f32_i32 v10, v9
v_mul_f32 v10, 0.25, v10
.irp reg,16,17,18,19
v_mov_b32 v\reg, v8
.endr
.if \fnuz
v_cvt_pk_fp8_f32 v16, v10, v10
v_cvt_pk_fp8_f32 v17, v10, v10 op_sel:[0,0,1]
v_cvt_pk_bf8_f32 v18, v10, v10
v_cvt_pk_bf8_f32 v19, v10, v10 op_sel:[0,0,1]
.else
v_cvt_pk_fp8_f32 v16.l, v10, v10
v_cvt_pk_fp8_f32 v17.h, v10, v10 op_sel:[0,0,1]
v_cvt_pk_bf8_f32 v18.l, v10, v10
v_cvt_pk_bf8_f32 v19.h, v10, v10 op_sel:[0,0,1]
.endif
.endm

.macro gh_fp8_sr_bytes op, dst, fnuz
.irp byte,0,1,2,3
v_mov_b32 v[\dst+\byte], v8
.if \fnuz
\op v[\dst+\byte], v10, v8 op_sel:[0,0,\byte&1,\byte>>1]
.else
\op v[\dst+\byte], v10, v8 byte_sel:\byte
.endif
.endr
.endm

.macro gh_shared_fp8_sr fnuz
clear_results
; These small integer inputs are exactly representable in both formats.
; Exercise byte selection without baking a rounding choice into the digest.
v_and_b32 v10, 7, v9
.if \fnuz
v_sub_u32 v10, v10, 3
.else
v_sub_nc_u32 v10, v10, 3
.endif
v_cvt_f32_i32 v10, v10
gh_fp8_sr_bytes v_cvt_sr_fp8_f32, 16, \fnuz
gh_fp8_sr_bytes v_cvt_sr_bf8_f32, 20, \fnuz
.endm
