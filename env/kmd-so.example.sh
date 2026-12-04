# Example environment for gfx1250 runs through the installed rocjitsu CLI.
#
# Set ROCJITSU_EXE if rocjitsu is outside PATH. Set ROCM_VENV to use a
# particular ROCm SDK and its IREE tools.

ROCM_VENV=${ROCM_VENV:-${VIRTUAL_ENV:-}}

if [[ -n "$ROCM_VENV" && -x "$ROCM_VENV/bin/rocm-sdk" ]]; then
  ROCM_VENV="$(cd "$ROCM_VENV" && pwd)"
  SDK_ROOT=$("$ROCM_VENV/bin/rocm-sdk" path --root)
  export ROCM_PATH="$SDK_ROOT"
  export HIP_PATH="$SDK_ROOT"
  export PATH="$ROCM_VENV/bin:$SDK_ROOT/bin:$PATH"
  export LD_LIBRARY_PATH="$SDK_ROOT/lib:$SDK_ROOT/lib64:$SDK_ROOT/lib/llvm/lib:${LD_LIBRARY_PATH:-}"
fi

unset HSA_MODEL_LIB
unset HSA_MODEL_TOPOLOGY
unset HSA_OVERRIDE_GFX_VERSION

ROCJITSU_RUN_WRAPPER=("${ROCJITSU_EXE:-rocjitsu}" --profile mi450x --)
if [[ ${ROCJITSU_RUN_WRAPPER[0]} == */* && ${ROCJITSU_RUN_WRAPPER[0]} != /* ]]; then
  ROCJITSU_RUN_WRAPPER[0]="$PWD/${ROCJITSU_RUN_WRAPPER[0]}"
fi
export HSA_ENABLE_SDMA=1
export ROCPROFILER_REGISTER_ENABLED=0
