.macro gh_input_word dst, cc, index, table:vararg
v_mov_b32 \dst, 0
.set .Lword\@, 0
.irp word,\table
v_cmp_eq_u32 \cc, .Lword\@, \index
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_mov_b32 v14, \word
v_cndmask_b32 \dst, \dst, v14, \cc
.set .Lword\@, .Lword\@+1
.endr
.endm

; The CTS inputs are integer numerators divided by four. Each sequence
; starts at the default MT19937 seed and uses the original modulo mapping.
; Store the signed bytes in lane order, with four numerators per word.
.macro gh_quarter_inputs dst, cc, table:vararg
v_bfe_u32 v12, v3, 2, 3
gh_input_word \dst, \cc, v12, \table
v_and_b32 v13, 3, v3
v_lshlrev_b32 v13, 3, v13
v_bfe_i32 \dst, \dst, v13, 8
v_cvt_f32_i32 \dst, \dst
v_mul_f32 \dst, 0.25, \dst
.endm

.macro gh_math_inputs cc
gh_quarter_inputs v8, \cc, 0x18240715, 0x150f0b08, 0x1211081f, 0x1f0f2207, 0x0b111d1c, 0x17211415, 0x1605120a, 0x040a1505
gh_quarter_inputs v9, \cc, 0x0410f301, 0x01fbf7f4, 0xfefdf40b, 0x0bfb0ef3, 0xf7fd0908, 0x030d0001, 0x02f1fef6, 0xf0f601f1
.endm

.macro gh_math_f32 cc, arch
gh_math_inputs \cc
v_rcp_f32 v16, v8
v_sqrt_f32 v17, v8
v_rsq_f32 v18, v8
v_sin_f32 v20, v9
v_cos_f32 v21, v9
v_log_f32 v22, v8
v_exp_f32 v23, v8
v_fract_f32 v24, v9
; The clamp builtin lowers to min/max on CDNA3/4 and minmax on RDNA3/4 and CDNA5.
.if \arch == 942 || \arch == 950
v_min_f32 v19, 0x7f7fffff, v18
v_max_f32 v19, 0xff7fffff, v19
v_med3_f32 v25, v9, v9, v9
.else
v_mov_b32 v12, 0x7f7fffff
.if \arch == 1100
v_minmax_f32 v19, v18, v12, 0xff7fffff
v_med3_f32 v25, v9, v9, v9
.else
v_minmax_num_f32 v19, v18, v12, 0xff7fffff
v_med3_num_f32 v25, v9, v9, v9
.endif
.endif
.endm

.macro gh_math_f64 cc, arch
gh_math_inputs \cc
v_cvt_f64_f32 v[10:11], v8
v_cvt_f64_f32 v[12:13], v9
v_rcp_f64 v[16:17], v[10:11]
v_sqrt_f64 v[18:19], v[10:11]
v_rsq_f64 v[20:21], v[10:11]
v_fract_f64 v[24:25], v[12:13]
v_mov_b32 v12, -1
v_mov_b32 v13, 0x7fefffff
.if \arch == 1201 || \arch == 1250
v_min_num_f64 v[22:23], v[12:13], v[20:21]
v_mov_b32 v13, 0xffefffff
v_max_num_f64 v[22:23], v[12:13], v[22:23]
.else
v_min_f64 v[22:23], v[20:21], v[12:13]
v_max_f64 v[22:23], v[22:23], -v[12:13]
.endif
.endm

.macro gh_math_f16 cc, arch, half
gh_math_inputs \cc
v_cvt_f16_f32 v10\half, v8
v_cvt_f16_f32 v11\half, v9
v_rcp_f16 v16\half, v10\half
v_sqrt_f16 v17\half, v10\half
v_rsq_f16 v18\half, v10\half
v_sin_f16 v19\half, v11\half
v_cos_f16 v20\half, v11\half
v_fract_f16 v21\half, v11\half
.if \arch == 1201 || \arch == 1250
v_med3_num_f16 v22\half, v11\half, v11\half, v11\half
.else
v_med3_f16 v22\half, v11\half, v11\half, v11\half
.endif
; Observe only the low half written by the operations.
.irp r,16,17,18,19,20,21,22
.if \arch == 1250
v_nop
.endif
v_and_b32 v\r, 0xffff, v\r
.endr
.endm

.macro gh_dot2 cc, arch
; Each input contains two signed five-bit numerators. Both operands use
; the same seeded sequence. Accumulators restart the generator at lane 0.
v_bfe_u32 v12, v3, 1, 4
gh_input_word v8, \cc, v12, 0x0101031b, 0x005f00fc, 0x0008033a, 0x005c00b8, 0x0308035d, 0x002400f8, 0x011c00dd, 0x032603dc, 0x009900d8, 0x037e0303, 0x00b90084, 0x00440039, 0x035e0364, 0x037e0101, 0x009e00c8, 0x00fd00db
v_and_b32 v13, 1, v3
v_lshlrev_b32 v13, 4, v13
v_lshrrev_b32 v8, v13, v8
v_bfe_i32 v10, v8, 0, 5
v_bfe_i32 v11, v8, 5, 5
v_cvt_f32_i32 v10, v10
v_cvt_f32_i32 v11, v11
v_mul_f32 v10, 0.25, v10
v_mul_f32 v11, 0.25, v11
.if \arch == 942
v_cvt_pkrtz_f16_f32 v8, v10, v11
.else
v_cvt_pk_rtz_f16_f32 v8, v10, v11
.endif
.if \arch != 942
; Taking the high 16 bits is exact for these quarter values.
v_lshrrev_b32 v9, 16, v10
v_and_b32 v11, 0xffff0000, v11
v_or_b32 v9, v9, v11
.endif
gh_quarter_inputs v10, \cc, 0x01fe02fe, 0x0401fdfd, 0x01030302, 0xff010202, 0x03fdfd02, 0xfd040004, 0xff030102, 0x02ff0103
.if \arch == 942
v_mov_b32 v16, v10
v_dot2c_f32_f16 v16, v8, v8
.else
.if \arch == 1100
v_mov_b32 v16, v10
v_dot2acc_f32_f16 v16, v8, v8
.else
v_dot2_f32_f16 v16, v8, v8, v10
.endif
v_cvt_f16_f32 v11.l, v10
v_lshrrev_b32 v12, 16, v10
v_dot2_f16_f16 v17.l, v8, v8, v11.l
v_dot2_bf16_bf16 v18.l, v9, v9, v12.l
v_dot2_f32_bf16 v19, v9, v9, v10
.endif
.endm

; The ldexp launch had 64 inputs. Select by local ID so the second wave
; of a wave32 workgroup uses the second half of the original sequence.
.macro gh_ldexp_inputs cc
v_lshrrev_b32 v12, 2, v0
gh_input_word v8, \cc, v12, 0x0801f8fb, 0x02ff07fc, 0x0008f9fa, 0x02fc05f8, 0xf808fafd, 0x010407f8, 0x08fc06fd, 0xf906fefc, 0x04f906f8, 0xfbfef803, 0x05f90404, 0x020401f9, 0xfafefb04, 0xfbfe0801, 0x04fe0608, 0x07fd06fb
v_and_b32 v13, 3, v0
v_lshlrev_b32 v13, 3, v13
v_bfe_i32 v8, v8, v13, 8
v_cvt_f32_i32 v8, v8
.endm

.macro gh_ldexp_f32_f16 cc, half
gh_ldexp_inputs \cc
v_mov_b32 v10, 0
v_cvt_f16_f32 v10\half, v8
.set .Lreg\@, 16
.irp n,-6,-3,-1,0,1,2,5
v_ldexp_f32 v[.Lreg\@], v8, \n
v_ldexp_f16_e64 v[.Lreg\@+7]\half, v10\half, \n
.set .Lreg\@, .Lreg\@+1
.endr
.endm

.macro gh_ldexp_f64 cc
gh_ldexp_inputs \cc
v_cvt_f64_f32 v[10:11], v8
.set .Lreg\@, 16
.irp n,-6,-3,-1,0,1,2,5
v_ldexp_f64 v[.Lreg\@:.Lreg\@+1], v[10:11], \n
.set .Lreg\@, .Lreg\@+2
.endr
.endm

; Sample order matches the ten CTS IEEE class representatives.
.macro gh_class_sample cc, index, f16, f32, dlo, dhi
v_cmp_eq_u32 \cc, \index, v12
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_mov_b32 v14, \f16
v_cndmask_b32 v8, v8, v14, \cc
v_mov_b32 v14, \f32
v_cndmask_b32 v9, v9, v14, \cc
v_mov_b32 v14, \dlo
v_cndmask_b32 v10, v10, v14, \cc
v_mov_b32 v14, \dhi
v_cndmask_b32 v11, v11, v14, \cc
.endm

.macro gh_classify cc, arch, lanes, half
v_and_b32 v12, 15, v3
v_mov_b32 v8, 0
v_mov_b32 v9, 0
v_mov_b32 v10, 0
v_mov_b32 v11, 0
gh_class_sample \cc, 1, 0x8000, 0x80000000, 0, 0x80000000
gh_class_sample \cc, 2, 0x3c00, 0x3f800000, 0, 0x3ff00000
gh_class_sample \cc, 3, 0xbc00, 0xbf800000, 0, 0xbff00000
gh_class_sample \cc, 4, 1, 1, 1, 0
gh_class_sample \cc, 5, 0x8001, 0x80000001, 1, 0x80000000
gh_class_sample \cc, 6, 0x7c00, 0x7f800000, 0, 0x7ff00000
gh_class_sample \cc, 7, 0xfc00, 0xff800000, 0, 0xfff00000
gh_class_sample \cc, 8, 0x7c01, 0x7f800001, 1, 0x7ff00000
gh_class_sample \cc, 9, 0x7e00, 0x7fc00000, 0, 0x7ff80000
.irp mask,1,2,4,8,16,32,64,128,256,512
v_mov_b32 v13, \mask
v_cmp_class_f16 \cc, v8\half, v13\half
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v14, 0, v13, \cc
v_or_b32 v16, v16, v14
v_cmp_class_f32 \cc, v9, v13
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v14, 0, v13, \cc
v_or_b32 v17, v17, v14
v_cmp_class_f64 \cc, v[10:11], v13
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v14, 0, v13, \cc
v_or_b32 v18, v18, v14
.endr
gh_quarter_inputs v8, \cc, 0xf609f408, 0xfe081203, 0x08ed0c10, 0x0202fcfc, 0xf90a14f0, 0x1406f7f0, 0xfb050610, 0xfa06ee14
.if \lanes == 64
gh_quarter_inputs v9, \cc, 0xf9fdf014, 0x0e0b0812, 0xff08fbf7, 0x0c0314ee, 0xf5f0f5ee, 0x05ef1310, 0xf2edf5f9, 0x0cf305f6
v_cmp_ge_u32 \cc, v3, 32
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v8, v8, v9, \cc
.endif
v_mov_b32 v9, 0x3ff
v_cmp_class_f32 \cc, v8, v9
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v19, 0, 1, \cc

; Original ordered-equality pattern, comparing lane modulo 4 and modulo 5.
v_and_b32 v8, 3, v3
v_mov_b32 v9, 0xcccccccd
v_mul_hi_u32 v9, v3, v9
v_lshrrev_b32 v9, 2, v9
v_mul_lo_u32 v9, 5, v9
.if \arch == 942 || \arch == 950
v_sub_u32 v9, v3, v9
.else
v_sub_nc_u32 v9, v3, v9
.endif
v_cvt_f32_u32 v8, v8
v_cvt_f32_u32 v9, v9
v_cmp_eq_f32 \cc, v8, v9
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v20, 0, 1, \cc
.endm

; Native F32 add/min/max use exact small integer inputs from CTS.
.macro gh_float_reduce cc, arch, lanes
gh_quarter_inputs v8, \cc, 0xf81c14ec, 0xf81ce8f4, 0xf80c18f0, 0xe41cfce4, 0xe800f408, 0xf404f41c, 0xf0e810fc, 0x0814100c
.if \lanes == 64
gh_quarter_inputs v9, \cc, 0x0cfc04f4, 0xf0000418, 0xe4f8fc08, 0xf4e4fcec, 0x0418ec00, 0xfc14fcf8, 0x10f4ece8, 0x18e8fcf4
v_cmp_ge_u32 \cc, v3, 32
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_cndmask_b32 v8, v8, v9, \cc
.endif
v_mov_b32 v9, v8
v_mov_b32 v10, v8
.set .Ldistance\@, 1
.rept 5+(\lanes/64)
v_xor_b32 v12, .Ldistance\@, v3
v_lshlrev_b32 v12, 2, v12
ds_bpermute_b32 v13, v12, v8
ds_bpermute_b32 v14, v12, v9
ds_bpermute_b32 v15, v12, v10
.if \arch >= 1201
s_wait_dscnt 0
v_min_num_f32 v9, v9, v14
v_max_num_f32 v10, v10, v15
.else
s_waitcnt lgkmcnt(0)
v_min_f32 v9, v9, v14
v_max_f32 v10, v10, v15
.endif
v_add_f32 v8, v8, v13
.set .Ldistance\@, 2*.Ldistance\@
.endr
v_mov_b32 v16, v8
v_mov_b32 v17, v9
v_mov_b32 v18, v10
.endm
