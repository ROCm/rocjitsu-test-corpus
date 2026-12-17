; GFX11.5 scalar floating point. Keep s4:s11 live for the checkpoint ABI.
; Use only s12:s15 so these probes fit the Wave64 kernel's SGPR allocation.
.macro gh_scalar_arithmetic type, a, b
clear_results
s_mov_b32 s12, \a
s_mov_b32 s13, \b
; Scalar results are independent of EXEC. Restore it before publishing them.
s_mov_b64 exec, 0
s_add_\type s14, s12, s13
s_sub_\type s15, s12, s13
s_mov_b64 exec, -1
s_nop 1
v_mov_b32 v16, s14
v_mov_b32 v17, s15
s_mul_\type s14, s12, s13
s_min_\type s15, s12, s13
s_nop 1
v_mov_b32 v18, s14
v_mov_b32 v19, s15
s_max_\type s14, s12, s13
s_fmac_\type s15, s12, s13
s_nop 1
v_mov_b32 v20, s14
v_mov_b32 v21, s15
s_ceil_\type s14, s12
s_floor_\type s15, s12
s_nop 1
v_mov_b32 v22, s14
v_mov_b32 v23, s15
s_trunc_\type s14, s12
s_rndne_\type s15, s12
s_nop 1
v_mov_b32 v24, s14
v_mov_b32 v25, s15
.endm

.macro gh_scalar_conversions
clear_results
s_mov_b32 s12, 0x4080be00
s_cvt_f32_f16 s13, s12
s_cvt_hi_f32_f16 s14, s12
s_cvt_pk_rtz_f16_f32 s15, s14, s13
s_nop 1
v_mov_b32 v16, s13
v_mov_b32 v17, s14
v_mov_b32 v18, s15
s_cvt_hi_f32_f16 s12, 1.0
s_cvt_f32_i32 s13, s8
s_cvt_f32_u32 s14, s8
s_cvt_f16_f32 s15, -0.5
s_nop 1
v_mov_b32 v19, s12
v_mov_b32 v20, s13
v_mov_b32 v21, s14
v_mov_b32 v22, s15
.endm

; Each bit records SCC for a different predicate. Compare both ordinary
; numbers and an unordered pair so negated comparisons are distinguishable.
.macro gh_compare_bit pred, type
s_cmp_\pred\()_\type s12, 1.0
s_addc_u32 s13, s13, s13
.endm

.macro gh_compare_mask type, value, dst
s_mov_b32 s12, \value
s_mov_b32 s13, 0
.irp pred, eq, ge, gt, le, lg, lt, neq, nge, ngt, nle, nlg, nlt, o, u
gh_compare_bit \pred, \type
.endr
s_nop 1
v_mov_b32 \dst, s13
.endm

.macro gh_scalar_compare type, nan
clear_results
gh_compare_mask \type, 0, v16
gh_compare_mask \type, \nan, v17
.endm
