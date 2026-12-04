"""Run one source case selected by run_gfx1250_regression.sh."""

import argparse
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tests"))
from test_suites import iree_impl  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", type=Path)
    parser.add_argument("artifacts", type=Path)
    parser.add_argument("wrapper", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    args.case = args.case.resolve()
    case = iree_impl.load_case(args.case)
    configs = iree_impl.load_target_configs(iree_impl.default_config_files())
    gfx1250 = [config for config in configs if config["target"] == "gfx1250"]
    if len(gfx1250) != 1:
        parser.error("expected one gfx1250 IREE target configuration")
    config = gfx1250[0]
    matmul = args.case.relative_to(iree_impl.CORPUS_ROOT).parts[0] == "matmul"
    if (
        case["name"] in config.get("skip_compile_tests", ())
        or case["name"] in config.get("skip_run_tests", ())
        or (case.get("compile_only") and not matmul)
    ):
        print(f"Skipping {case['name']} per its IREE configuration")
        return 77

    device = f"--device={os.environ['DEVICE']}"
    if not matmul:
        flags = [
            flag for flag in config["iree_run_module_flags"] if not flag.startswith("--device=")
        ]
        config["iree_run_module_flags"] = [*flags, device]
        iree_impl.run_case(args.case, config, args.artifacts, run_wrapper=args.wrapper)
        return 0

    # These call modules import IREE's matmul_test functions for numerical
    # validation. The generic iree-run-module binary cannot supply them.
    modules = iree_impl.build_case(args.case, config, args.artifacts)["modules"]
    command = [
        *args.wrapper,
        os.environ["IREE_E2E_MATMUL_TEST"],
        device,
        *(f"--module={module}" for module in modules),
        f"--require_exact_results={os.environ['MATMUL_REQUIRE_EXACT_RESULTS']}",
        f"--acceptable_fp_delta={os.environ['MATMUL_ACCEPTABLE_FP_DELTA']}",
    ]
    # Keep the runtime directly supervised by the regression timeout.
    os.execvp(command[0], command)


if __name__ == "__main__":
    raise SystemExit(main())
