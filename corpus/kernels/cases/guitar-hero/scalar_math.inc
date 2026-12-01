; The CTS inputs are integer numerators divided by four. Each sequence
; starts at the default MT19937 seed and uses the original modulo mapping.
; Store the signed bytes in lane order, with four numerators per word.
.macro gh_quarter_inputs dst, cc, table:vararg
v_bfe_u32 v12, v3, 2, 3
v_mov_b32 \dst, 0
.set .Lword\@, 0
.irp word,\table
v_cmp_eq_u32 \cc, .Lword\@, v12
v_mov_b32 v14, \word
v_cndmask_b32 \dst, \dst, v14, \cc
.set .Lword\@, .Lword\@+1
.endr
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
