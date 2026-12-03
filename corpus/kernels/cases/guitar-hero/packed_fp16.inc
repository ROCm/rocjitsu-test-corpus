; Reproduce the original seeded FP32 quarter inputs for the packed RTZ cast.
.macro gh_pkrtz_input lane, quarters, carry
v_cmp_eq_u32 \carry, \lane, v7
.ifdef GH_GFX1201_ALU_HAZARDS
s_wait_alu 0xfffd
.else
.ifdef GH_GFX9_ALU_HAZARDS
s_nop 1
.endif
.endif
v_mov_b32 v9, \quarters
v_cndmask_b32 v8, v8, v9, \carry
.endm

.macro gh_pkrtz_pair carry
clear_results
v_and_b32 v7, 31, v3
v_mov_b32 v8, 0
gh_pkrtz_input 0, 0x0bf5, \carry
gh_pkrtz_input 1, 0x0ada, \carry
gh_pkrtz_input 2, 0xf4eb, \carry
gh_pkrtz_input 3, 0x0ddd, \carry
gh_pkrtz_input 4, 0xf114, \carry
gh_pkrtz_input 5, 0xeff1, \carry
gh_pkrtz_input 6, 0xde0b, \carry
gh_pkrtz_input 7, 0x1125, \carry
gh_pkrtz_input 8, 0x2102, \carry
gh_pkrtz_input 9, 0x0ce2, \carry
gh_pkrtz_input 10, 0x24e0, \carry
gh_pkrtz_input 11, 0xfd0d, \carry
gh_pkrtz_input 12, 0xdd0b, \carry
gh_pkrtz_input 13, 0xff27, \carry
gh_pkrtz_input 14, 0x2527, \carry
gh_pkrtz_input 15, 0x1df6, \carry
gh_pkrtz_input 16, 0x1c12, \carry
gh_pkrtz_input 17, 0xeb17, \carry
gh_pkrtz_input 18, 0xe6dc, \carry
gh_pkrtz_input 19, 0x0ef1, \carry
gh_pkrtz_input 20, 0xf6ed, \carry
gh_pkrtz_input 21, 0xdbf5, \carry
gh_pkrtz_input 22, 0x1401, \carry
gh_pkrtz_input 23, 0xe2ff, \carry
gh_pkrtz_input 24, 0x25eb, \carry
gh_pkrtz_input 25, 0x01f4, \carry
gh_pkrtz_input 26, 0x1a1f, \carry
gh_pkrtz_input 27, 0x08f0, \carry
gh_pkrtz_input 28, 0x1ff4, \carry
gh_pkrtz_input 29, 0xfeee, \carry
gh_pkrtz_input 30, 0x0209, \carry
gh_pkrtz_input 31, 0x1b21, \carry
v_bfe_i32 v9, v8, 0, 8
v_bfe_i32 v10, v8, 8, 8
v_cvt_f32_i32 v9, v9
v_cvt_f32_i32 v10, v10
v_mul_f32 v9, 0.25, v9
v_mul_f32 v10, 0.25, v10
v_cvt_pkrtz_f16_f32 v16, v9, v10
.endm
