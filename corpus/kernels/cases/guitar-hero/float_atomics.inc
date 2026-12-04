; The CAS cases share one address within each wave. Native F64 add shares an
; address across the workgroup. Exact integer-valued contributions make the
; recorded final values independent of atomic ordering.
.macro gh_float_atomic_wait arch
.if (\arch == 1250) || (\arch == 1201)
s_wait_loadcnt 0
s_wait_storecnt 0
.elseif \arch == 1100
s_waitcnt vmcnt(0)
s_waitcnt_vscnt null, 0
.else
s_waitcnt 0
.endif
.endm

.macro gh_float_atomic_address arch, wave, group
.if \arch >= 1100
s_load_b64 s[14:15], s[0:1], 32
.else
s_load_dwordx2 s[14:15], s[0:1], 32
.endif
.if (\arch == 1250) || (\arch == 1201)
s_wait_kmcnt 0
.else
s_waitcnt lgkmcnt(0)
.endif
s_lshl_b32 s12, \group, 12
s_add_u32 s14, s14, s12
s_addc_u32 s15, s15, 0
v_and_b32 v38, 64-\wave, v0
; Wave32 atomics use one slot at the start of each 2 KiB slice.
v_lshlrev_b32 v38, 6, v38
.endm

.macro gh_global_atomic_add_f32 arch, result
.if (\arch == 1250) || (\arch == 1201)
global_atomic_add_f32 \result, v38, v40, s[14:15] th:TH_ATOMIC_RETURN
.elseif \arch == 1100
global_atomic_add_f32 \result, v38, v40, s[14:15] glc
.else
global_atomic_add_f32 \result, v38, v40, s[14:15] sc0
.endif
gh_float_atomic_wait \arch
.endm

; Record the old value before each of two serialized adds, then contend
; with all lanes. Only the wave's first lane writes the two recorded values.
.macro gh_float_add_f32 arch, wave, mask
v_mov_b32 v40, 0
s_mov_b\wave \mask, 1
.if \arch >= 1100
global_store_b32 v38, v40, s[14:15]
.else
global_store_dword v38, v40, s[14:15]
.endif
gh_float_atomic_wait \arch
v_mov_b32 v40, 5.0
gh_global_atomic_add_f32 \arch, v17
v_mov_b32 v40, 7.0
gh_global_atomic_add_f32 \arch, v28
s_mov_b\wave \mask, -1
v_mov_b32 v40, 1.0
gh_global_atomic_add_f32 \arch, v49
.if (\arch == 1250) || (\arch == 1201)
global_load_b32 v16, v38, s[14:15] scope:SCOPE_SE
.elseif \arch == 1100
global_load_b32 v16, v38, s[14:15] glc
.else
global_load_dword v16, v38, s[14:15] sc0
.endif
gh_float_atomic_wait \arch
.endm

; Start with an assumed zero and use the returned old bits after each miss.
; The arithmetic only uses small integers, so the sums and reductions are exact.
.macro gh_float_atomic arch, wave, flags, mask, op, result
.if \op >= 4
v_mov_b32 v40, 0
s_mov_b\wave \mask, 1
.if \arch >= 1100
global_store_b32 v38, v40, s[14:15]
.else
global_store_dword v38, v40, s[14:15]
.endif
.else
v_mov_b32 v40, 0
v_mov_b32 v41, 0
s_mov_b\wave \mask, 1
.if \arch >= 1100
global_store_b64 v38, v[40:41], s[14:15]
.else
global_store_dwordx2 v38, v[40:41], s[14:15]
.endif
.endif
gh_float_atomic_wait \arch
s_mov_b\wave \mask, -1
v_mov_b32 v42, 0
v_mov_b32 v43, 0
v_and_b32 v44, 7, v0
v_cvt_f32_u32 v44, v44
v_add_f32 v44, -3.0, v44
v_cvt_f64_f32 v[46:47], v44

.Lfloat_atomic_retry\@:
.if \op == 1
v_add_f64 v[40:41], v[42:43], 1.0
.elseif \op == 2
v_min_f64 v[40:41], v[42:43], v[46:47]
.elseif \op == 3
v_max_f64 v[40:41], v[42:43], v[46:47]
.elseif \op == 4
v_min_f32 v40, v42, v44
.elseif \op == 5
v_max_f32 v40, v42, v44
.elseif \op == 6
v_mov_b32 v45, 0x40003c00 ; {1, 2} encoded as FP16.
v_pk_add_f16 v40, v42, v45
.else
; Promote independent BF16 halves to F32. The exact results need no rounding.
v_lshlrev_b32 v45, 16, v42
v_and_b32 v48, 0xffff0000, v42
v_add_f32 v45, v45, 1.0
v_add_f32 v48, v48, 2.0
v_lshrrev_b32 v45, 16, v45
v_and_b32 v48, 0xffff0000, v48
v_or_b32 v40, v45, v48
.endif

.if \op >= 4
v_mov_b32 v41, v42
.if (\arch == 1250) || (\arch == 1201)
global_atomic_cmpswap_b32 v49, v38, v[40:41], s[14:15] th:TH_ATOMIC_RETURN
.elseif \arch == 1100
global_atomic_cmpswap_b32 v49, v38, v[40:41], s[14:15] glc
.else
global_atomic_cmpswap v49, v38, v[40:41], s[14:15] sc0
.endif
gh_float_atomic_wait \arch
v_cmp_ne_u32 \flags, v49, v42
v_mov_b32 v42, v49
.else
.if (\arch == 1250) || (\arch == 1201)
global_atomic_cmpswap_b64 v[50:51], v38, v[40:43], s[14:15] th:TH_ATOMIC_RETURN
.elseif \arch == 1100
global_atomic_cmpswap_b64 v[50:51], v38, v[40:43], s[14:15] glc
.else
global_atomic_cmpswap_x2 v[50:51], v38, v[40:43], s[14:15] sc0
.endif
gh_float_atomic_wait \arch
v_cmp_ne_u64 \flags, v[50:51], v[42:43]
v_mov_b32 v42, v50
v_mov_b32 v43, v51
.endif
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
s_and_b\wave \mask, \mask, \flags
s_cbranch_execnz .Lfloat_atomic_retry\@
s_mov_b\wave \mask, -1

.if \op >= 4
.if (\arch == 1250) || (\arch == 1201)
global_load_b32 v[\result], v38, s[14:15] scope:SCOPE_SE
.elseif \arch == 1100
global_load_b32 v[\result], v38, s[14:15] glc
.else
global_load_dword v[\result], v38, s[14:15] sc0
.endif
.else
.if (\arch == 1250) || (\arch == 1201)
global_load_b64 v[\result:\result+1], v38, s[14:15] scope:SCOPE_SE
.elseif \arch == 1100
global_load_b64 v[\result:\result+1], v38, s[14:15] glc
.else
global_load_dwordx2 v[\result:\result+1], v38, s[14:15] sc0
.endif
.endif
gh_float_atomic_wait \arch
.endm

.macro gh_float_add_f64 arch, wave, flags, mask
.if (\arch == 942) || (\arch == 950) || (\arch == 1250)
v_mov_b32 v39, 0
v_mov_b32 v40, 0
v_mov_b32 v41, 0
v_cmp_eq_u32 \flags, 0, v0
.if \arch != 1250
s_nop 1
.endif
s_mov_b\wave \mask, \flags
.if \arch == 1250
global_store_b64 v39, v[40:41], s[14:15] scope:SCOPE_DEV
.else
global_store_dwordx2 v39, v[40:41], s[14:15]
.endif
gh_float_atomic_wait \arch
s_mov_b\wave \mask, -1
.if \arch == 1250
s_barrier_signal -1
s_barrier_wait -1
.else
s_barrier
.endif

v_and_b32 v44, 7, v0
v_cvt_f32_u32 v44, v44
v_add_f32 v44, -3.0, v44
v_cvt_f64_f32 v[40:41], v44
.if \arch == 1250
global_atomic_add_f64 v39, v[40:41], s[14:15] scope:SCOPE_DEV
.else
global_atomic_add_f64 v39, v[40:41], s[14:15]
.endif
gh_float_atomic_wait \arch
.if \arch == 1250
s_barrier_signal -1
s_barrier_wait -1
global_load_b64 v[18:19], v39, s[14:15] scope:SCOPE_DEV
.else
s_barrier
global_load_dwordx2 v[18:19], v39, s[14:15] sc0
.endif
gh_float_atomic_wait \arch
; All waves must read the shared value before the next case reuses the slot.
.if \arch == 1250
s_barrier_signal -1
s_barrier_wait -1
.endif
.else
gh_float_atomic \arch, \wave, \flags, \mask, 1, 18
.endif
.endm

.macro gh_float_atomics arch, wave, group
clear_results
gh_float_atomic_address \arch, \wave, \group
.if \wave == 32
gh_float_add_f32 \arch, 32, exec_lo
gh_float_add_f64 \arch, 32, vcc_lo, exec_lo
gh_float_atomic \arch, 32, vcc_lo, exec_lo, 2, 20
gh_float_atomic \arch, 32, vcc_lo, exec_lo, 3, 22
gh_float_atomic \arch, 32, vcc_lo, exec_lo, 4, 24
gh_float_atomic \arch, 32, vcc_lo, exec_lo, 5, 25
gh_float_atomic \arch, 32, vcc_lo, exec_lo, 6, 26
gh_float_atomic \arch, 32, vcc_lo, exec_lo, 7, 27
.else
gh_float_add_f32 \arch, 64, exec
gh_float_add_f64 \arch, 64, vcc, exec
gh_float_atomic \arch, 64, vcc, exec, 2, 20
gh_float_atomic \arch, 64, vcc, exec, 3, 22
gh_float_atomic \arch, 64, vcc, exec, 4, 24
gh_float_atomic \arch, 64, vcc, exec, 5, 25
gh_float_atomic \arch, 64, vcc, exec, 6, 26
gh_float_atomic \arch, 64, vcc, exec, 7, 27
.endif
.endm
