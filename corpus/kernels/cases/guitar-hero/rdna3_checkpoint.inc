.macro clear_results
.irp r,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
v_mov_b32 v\r, 0
.endr
.endm
; Fold under the current EXEC so every active iteration affects the rolling hashes.
.macro fold_results
.irp r,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
v_xor_b32 v60, v60, v\r
v_mul_lo_u32 v60, 0x01000193, v60
v_alignbit_b32 v61, v61, v61, 27
v_add_nc_u32 v61, v61, v\r
v_xor_b32 v61, 0x9e3779b9, v61
.endr
.endm

.macro checkpoint id
; The same binary supports smoke checks, timing and checkpoint dumps.
s_cmp_eq_u32 s9, \id+1
s_cbranch_scc0 .Lno_trace\@
v_lshlrev_b32 v62, 6, v0
global_store_b128 v62, v[16:19], s[6:7] offset:0
global_store_b128 v62, v[20:23], s[6:7] offset:16
global_store_b128 v62, v[24:27], s[6:7] offset:32
global_store_b128 v62, v[28:31], s[6:7] offset:48
.Lno_trace\@:
; Ordered rolling hashes observe result bits, including inactive lanes.
fold_results
v_lshlrev_b32 v62, 3, v0
v_add_nc_u32 v62, 512*\id, v62
global_store_b64 v62, v[60:61], s[4:5]
s_cmp_eq_u32 s11, \id+1
s_cbranch_scc0 .Lcontinue\@
s_waitcnt_vscnt null, 0
s_endpgm
.Lcontinue\@:
.endm

.macro gh_entry name
.protected \name
.globl \name
.type \name,@function
.p2align 8
\name:
.endm
