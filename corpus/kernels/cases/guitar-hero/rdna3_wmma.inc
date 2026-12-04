; RDNA3 replicates the sixteen K elements in every lane that owns the
; same row or column. The two formats share the logical input pattern.
.macro gh_rdna3_wmma_factor_pair dst, salt, slot, step, bias, bf16
v_add_nc_u32 v8, \step*(\slot), \salt
v_add_nc_u32 v9, \step*(\slot+1), \salt
v_and_b32 v8, 7, v8
v_and_b32 v9, 7, v9
v_sub_nc_u32 v8, v8, \bias
v_sub_nc_u32 v9, v9, \bias
v_cvt_f32_i32 v8, v8
v_cvt_f32_i32 v9, v9
.if \bf16
v_lshrrev_b32 v8, 16, v8
v_and_b32 v9, 0xffff0000, v9
v_or_b32 \dst, v8, v9
.else
v_cvt_pkrtz_f16_f32 \dst, v8, v9
.endif
.endm

.macro gh_rdna3_wmma_factors bf16
v_and_b32 v11, 15, v3
v_lshrrev_b32 v12, 3, v11
v_add_nc_u32 v12, v12, v11
v_lshrrev_b32 v13, 2, v11
v_mad_u32_u24 v13, v11, 3, v13
.set .Lreg\@, 0
.rept 8
; Shift the upper eight K elements so each half has a distinct pattern.
.set .Lslot\@, 2*.Lreg\@+(.Lreg\@>>2)
gh_rdna3_wmma_factor_pair v[32+.Lreg\@], v12, .Lslot\@, 5, 3, \bf16
gh_rdna3_wmma_factor_pair v[40+.Lreg\@], v13, .Lslot\@, 7, 4, \bf16
.set .Lreg\@, .Lreg\@+1
.endr
.endm

.macro gh_rdna3_wmma_f32 op, wave
clear_results
.set .Lreg\@, 0
.rept 256/\wave
v_add_nc_u32 v8, 3*.Lreg\@, v3
v_and_b32 v8, 7, v8
v_sub_nc_u32 v8, v8, 4
v_cvt_f32_i32 v[48+.Lreg\@], v8
.set .Lreg\@, .Lreg\@+1
.endr
\op v[16:15+256/\wave], v[32:39], v[40:47], v[48:47+256/\wave]
.endm

.macro gh_rdna3_wmma_packed op, wave, bf16, tied, high
clear_results
; Different low and high C values expose a wrong accumulator selector.
; The disjoint form gets its own destination canary.
.set .Lreg\@, 0
.rept 256/\wave
gh_rdna3_wmma_factor_pair v[48+.Lreg\@], v3, 2*.Lreg\@, 3, 4, \bf16
.if \tied
v_mov_b32 v[16+.Lreg\@], v[48+.Lreg\@]
.else
v_mov_b32 v[16+.Lreg\@], 0x2a003400
.endif
.set .Lreg\@, .Lreg\@+1
.endr
.if \tied
\op v[16:15+256/\wave], v[32:39], v[40:47], v[16:15+256/\wave] op_sel:[0,0,\high]
.else
\op v[16:15+256/\wave], v[32:39], v[40:47], v[48:47+256/\wave] op_sel:[0,0,\high]
.endif
.endm
