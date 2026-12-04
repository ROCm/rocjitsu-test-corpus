#!/usr/bin/env bash
set -uo pipefail

usage() {
  cat <<'EOF'
Usage:
  ./scripts/run_gfx1250_regression.sh [options] ENV_FILE

Sources ENV_FILE, then runs the gfx1250 IREE e2e and matmul checks. Supports
checked-in IREE sources and older packages of precompiled VMFBs.

Options:
  --out-dir DIR       Output directory for results.csv and logs.
  --only KIND         all, e2e, or matmul. Default: all.
  --list             Print commands without running them.
  -h, --help         Show this help.

Environment overrides:
  DEVICE                         Default: hip
  TIMEOUT_SECS                   Default: 0, meaning no timeout
  IREE_CHECK_MODULE              Default: iree-check-module
  IREE_E2E_MATMUL_TEST           Default: iree-e2e-matmul-test
  MATMUL_REQUIRE_EXACT_RESULTS   Default: false
  MATMUL_ACCEPTABLE_FP_DELTA     Default: 1e-04
  PYTHON                         Default: python3 (for IREE source cases)
  ROCJITSU_RUN_WRAPPER           Optional command array in ENV_FILE for runtime.
EOF
}

die() {
  echo "error: $*" >&2
  exit 2
}

csv_escape() {
  local s=${1//\"/\"\"}
  printf '"%s"' "$s"
}

fmt_ms_as_s() {
  local ms=$1
  printf '%d.%03d' "$((ms / 1000))" "$((ms % 1000))"
}

quote_command() {
  local arg
  printf '%q' "$1"
  shift
  for arg in "$@"; do
    printf ' %q' "$arg"
  done
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT="${REPO_ROOT:-$repo_root}"
source_case_runner="$repo_root/scripts/run_gfx1250_source_case.py"

env_file=
out_dir=${OUT_DIR:-}
only=all
list_only=0
ROCJITSU_RUN_WRAPPER=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out-dir)
      [[ $# -ge 2 ]] || die "--out-dir requires a value"
      out_dir=$2
      shift 2
      ;;
    --only)
      [[ $# -ge 2 ]] || die "--only requires a value"
      only=$2
      shift 2
      ;;
    --list)
      list_only=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      [[ -z "$env_file" ]] || die "only one ENV_FILE may be provided"
      env_file=$1
      shift
      ;;
  esac
done

[[ -n "$env_file" ]] || { usage >&2; exit 2; }
[[ -r "$env_file" ]] || die "cannot read env file: $env_file"
case "$only" in
  all|e2e|matmul) ;;
  *) die "--only must be all, e2e, or matmul" ;;
esac

env_file="$(cd "$(dirname "$env_file")" && pwd)/$(basename "$env_file")"

set -a
# shellcheck source=/dev/null
source "$env_file"
set +a

export LC_ALL=C

DEVICE=${DEVICE:-hip}
PYTHON=${PYTHON:-python3}
TIMEOUT_SECS=${TIMEOUT_SECS:-0}
IREE_CHECK_MODULE=${IREE_CHECK_MODULE:-iree-check-module}
IREE_E2E_MATMUL_TEST=${IREE_E2E_MATMUL_TEST:-iree-e2e-matmul-test}
MATMUL_REQUIRE_EXACT_RESULTS=${MATMUL_REQUIRE_EXACT_RESULTS:-false}
MATMUL_ACCEPTABLE_FP_DELTA=${MATMUL_ACCEPTABLE_FP_DELTA:-1e-04}

[[ "$TIMEOUT_SECS" =~ ^[0-9]+$ ]] || die "TIMEOUT_SECS must be an integer"
if (( list_only == 0 )); then
  if [[ "$only" == all || "$only" == matmul ]]; then
    command -v "$IREE_E2E_MATMUL_TEST" >/dev/null 2>&1 || die "missing tool in PATH: $IREE_E2E_MATMUL_TEST"
  fi
fi

if [[ -z "$out_dir" ]]; then
  env_name=$(basename "$env_file")
  env_name=${env_name%.sh}
  out_dir="$REPO_ROOT/results-$env_name-$(date +%Y%m%d-%H%M%S)"
fi

if (( list_only == 0 )); then
  mkdir -p "$out_dir/logs" || die "cannot create output directory: $out_dir"
  out_dir="$(cd "$out_dir" && pwd)"
  results_csv="$out_dir/results.csv"
  printf 'kind,name,status,elapsed_s,returncode,log\n' > "$results_csv"
else
  results_csv=
fi

total=0
failures=0
skips=0

run_case() {
  local kind=$1
  local name=$2
  local format=$3
  shift 3

  if (( list_only != 0 )); then
    printf '[%s] %s: ' "$kind" "$name"
    quote_command "$@"
    printf '\n'
    total=$((total + 1))
    return 0
  fi

  local safe_name=${name//[^A-Za-z0-9_.-]/_}
  local log="$out_dir/logs/${kind}_${safe_name}.log"
  {
    printf 'ENV_FILE: %q\n' "$env_file"
    printf 'PWD: %q\n' "$(pwd)"
    printf 'COMMAND: '
    quote_command "$@"
    printf '\n\n'
  } > "$log"

  printf '%-6s %-56s ' "$kind" "$name"
  local start_ns end_ns elapsed_ms elapsed_s rc status
  start_ns=$(date +%s%N)
  if (( TIMEOUT_SECS > 0 )); then
    timeout --kill-after=5s "$TIMEOUT_SECS" "$@" >> "$log" 2>&1
  else
    "$@" >> "$log" 2>&1
  fi
  rc=$?
  end_ns=$(date +%s%N)
  elapsed_ms=$(((end_ns - start_ns) / 1000000))
  elapsed_s=$(fmt_ms_as_s "$elapsed_ms")

  if [[ "$rc" -eq 0 ]]; then
    status=PASS
  elif [[ "$rc" -eq 77 && "$format" == source ]]; then
    status=SKIP
    skips=$((skips + 1))
  else
    status=FAIL
    failures=$((failures + 1))
  fi
  total=$((total + 1))

  printf '%s %ss\n' "$status" "$elapsed_s"
  csv_escape "$kind" >> "$results_csv"
  printf ',' >> "$results_csv"
  csv_escape "$name" >> "$results_csv"
  printf ',%s,%s,%s,' "$status" "$elapsed_s" "$rc" >> "$results_csv"
  csv_escape "$log" >> "$results_csv"
  printf '\n' >> "$results_csv"
}

run_source_cases() {
  local kind=$1
  local root="$REPO_ROOT/corpus/iree/$kind"
  shopt -s nullglob
  local cases=("$root"/*/*.json)
  shopt -u nullglob
  (( ${#cases[@]} > 0 )) || die "no $kind VMFBs or source cases found under $REPO_ROOT/corpus"
  local settings=("DEVICE=$DEVICE")
  if [[ "$kind" == matmul ]]; then
    settings+=("IREE_E2E_MATMUL_TEST=$IREE_E2E_MATMUL_TEST"
               "MATMUL_REQUIRE_EXACT_RESULTS=$MATMUL_REQUIRE_EXACT_RESULTS"
               "MATMUL_ACCEPTABLE_FP_DELTA=$MATMUL_ACCEPTABLE_FP_DELTA")
  fi
  local case_file name
  for case_file in "${cases[@]}"; do
    name=${case_file#"$root"/}
    run_case "$kind" "${name%.json}" source env "${settings[@]}" "$PYTHON" "$source_case_runner" \
      "$case_file" "$out_dir/artifacts" "${ROCJITSU_RUN_WRAPPER[@]}"
  done
}

run_e2e_cases() {
  shopt -s nullglob
  local vmfbs=("$REPO_ROOT"/corpus/e2e/*.vmfb)
  shopt -u nullglob

  if [[ "${#vmfbs[@]}" -eq 0 ]]; then
    run_source_cases e2e
    return
  fi
  if (( list_only == 0 )); then
    command -v "$IREE_CHECK_MODULE" >/dev/null 2>&1 || die "missing tool in PATH: $IREE_CHECK_MODULE"
  fi

  local vmfb name
  for vmfb in "${vmfbs[@]}"; do
    name=$(basename "$vmfb" .vmfb)
    run_case e2e "$name" vmfb "${ROCJITSU_RUN_WRAPPER[@]}" \
      "$IREE_CHECK_MODULE" \
      --device="$DEVICE" \
      --module="$vmfb"
  done
}

run_matmul_cases() {
  shopt -s nullglob
  local matmul_vmfbs=("$REPO_ROOT"/corpus/matmul/*/*_matmul.vmfb)
  shopt -u nullglob

  if [[ "${#matmul_vmfbs[@]}" -eq 0 ]]; then
    run_source_cases matmul
    return
  fi

  local matmul_vmfb calls_vmfb name
  for matmul_vmfb in "${matmul_vmfbs[@]}"; do
    calls_vmfb=${matmul_vmfb%_matmul.vmfb}_calls.vmfb
    [[ -r "$calls_vmfb" ]] || die "missing calls VMFB for $matmul_vmfb"
    name=$(basename "$(dirname "$matmul_vmfb")")
    run_case matmul "$name" vmfb "${ROCJITSU_RUN_WRAPPER[@]}" \
      "$IREE_E2E_MATMUL_TEST" \
      --device="$DEVICE" \
      --module="$matmul_vmfb" \
      --module="$calls_vmfb" \
      --require_exact_results="$MATMUL_REQUIRE_EXACT_RESULTS" \
      --acceptable_fp_delta="$MATMUL_ACCEPTABLE_FP_DELTA"
  done
}

echo "env:    $env_file"
echo "device: $DEVICE"
echo "only:   $only"
if (( list_only == 0 )); then
  echo "out:    $out_dir"
fi

case "$only" in
  all)
    run_e2e_cases
    run_matmul_cases
    ;;
  e2e)
    run_e2e_cases
    ;;
  matmul)
    run_matmul_cases
    ;;
esac

if (( list_only != 0 )); then
  echo "listed $total command(s)"
  exit 0
fi

echo
echo "results: $results_csv"
echo "passed:  $((total - failures - skips))/$total"
echo "skipped: $skips/$total"
echo "failed:  $failures/$total"

if (( failures != 0 )); then
  exit 1
fi
