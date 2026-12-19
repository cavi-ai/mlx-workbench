import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid

from mlx_workbench.atomicio import write_text_atomic
from scripts.native_gguf_acceptance import load_manifest
from scripts.release_candidate import capture, file_digest, validate_summary


REPO = Path(__file__).resolve().parent.parent
ENGINE = REPO / "vendor/mlx-agent"
CONTRACT_TESTS = (
    "CrossBoundaryE2ETests/testRealMLXAgentCLISubprocessArgparseParity",
    "CrossBoundaryE2ETests/testRealEndpointMemoryPolicyResetAndReadbackRoundTrip",
    "WorkbenchKeySetupTests/testPinnedAgentCreatesAndInspectsServingKeysWithoutChangingTheSelectedFile",
)
CONTRACT_CASES = len(CONTRACT_TESTS)
EVIDENCE_NAME = "mlx-workbench-e2e.json"


def command_output(*argv, cwd=REPO):
    return subprocess.check_output(argv, cwd=cwd, text=True, timeout=30).strip()


def candidate():
    status_args = ("git", "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none")
    if command_output(*status_args, cwd=REPO) or command_output(*status_args, cwd=ENGINE):
        raise ValueError("Release E2E requires a clean Workbench checkout and engine.")
    commit = command_output("git", "rev-parse", "HEAD", cwd=REPO)
    ref = command_output("git", "rev-parse", f"{commit}:vendor/mlx-agent", cwd=REPO)
    if command_output("git", "rev-parse", "HEAD", cwd=ENGINE) != ref:
        raise ValueError("The engine checkout does not match the release candidate pin.")
    return {
        "commit": commit,
        "engine_revision": ref,
        "version": command_output(sys.executable, "-c", "from mlx_workbench import __version__; print(__version__)"),
    }


def counters(summary, count):
    validate_summary(summary, count)
    return {key: summary[key] for key in ("result", "totalTestCount", "passedTests", "failedTests", "skippedTests", "expectedFailures")}


def verify_evidence(receipt, identity):
    if (not isinstance(receipt, dict) or type(receipt.get("schema")) is not int or receipt["schema"] != 1
            or any(receipt.get(key) != value for key, value in identity.items())):
        raise ValueError("E2E evidence does not match this Workbench commit, engine pin and version.")
    stages = receipt.get("stages", {})
    if not isinstance(stages, dict) or stages.get("python_contract") != "passed":
        raise ValueError("The Python contract gate did not pass.")
    counters(stages.get("swift_contract", {}), CONTRACT_CASES)
    native = stages.get("native", {})
    digest = native.get("manifest_sha256") if isinstance(native, dict) else None
    if not isinstance(digest, str) or not re.fullmatch(r"[a-f0-9]{64}", digest):
        raise ValueError("Real-model acceptance is missing.")
    counters(native.get("summary", {}), 1)


def run(argv, output, name, env, timeout=900):
    log = output / (name + ".log")
    if capture(argv, cwd=REPO, env=env, log_path=log, timeout=timeout):
        raise ValueError(f"{name} failed; see {log}")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Validate a Workbench release candidate.")
    parser.add_argument("--derived-data", type=Path, default=Path(".run/swift-build"))
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--manifest")
    mode.add_argument("--contract-only", action="store_true")
    mode.add_argument("--verify-evidence", type=Path)
    args = parser.parse_args(argv)
    if args.manifest is not None and not Path(args.manifest).is_absolute():
        parser.error("Real-model acceptance requires an absolute RUNTIME_MANIFEST.")
    identity = candidate()
    if args.verify_evidence:
        verify_evidence(json.loads(args.verify_evidence.read_text()), identity)
        print("Release E2E evidence matches the candidate.")
        return 0

    output = REPO / ".run/release-e2e" / uuid.uuid4().hex
    output.mkdir(mode=0o700, parents=True)
    print(f"Release E2E evidence: {output}", flush=True)
    stages = {}
    receipt = {"schema": 1, **identity, "stages": stages}
    status = 1
    try:
        if not args.contract_only:
            manifest_path = Path(args.manifest).resolve()
            digest = file_digest(manifest_path)
            manifest = load_manifest(str(manifest_path), expected_digest=digest)
            if manifest.agent_home != ENGINE.resolve():
                raise ValueError("The runtime manifest must name this candidate's pinned engine checkout.")
        env = dict(os.environ)
        run([sys.executable, "-m", "unittest", "tests.test_swift_mlx_agent_contract", "-v"], output, "python-contract", env)
        stages["python_contract"] = "passed"
        result = output / "contract.xcresult"
        run(["xcodebuild", "-skipPackagePluginValidation", "-disableAutomaticPackageResolution",
             "-project", "mlx-mac/mlx-mac.xcodeproj", "-scheme", "mlx-workbench",
             "-configuration", "Debug", "-destination", "platform=macOS,arch=arm64",
             "-derivedDataPath", str(args.derived_data.resolve()), "-resultBundlePath", str(result),
             "-parallel-testing-enabled", "NO",
             *(f"-only-testing:mlx-workbenchTests/{test}" for test in CONTRACT_TESTS),
             "test"], output, "swift-contract", env)
        summary = json.loads(command_output("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result)))
        stages["swift_contract"] = counters(summary, CONTRACT_CASES)
        if not args.contract_only:
            index = output / "native-evidence-path.txt"
            run(["make", "accept-native-gguf", f"RUNTIME_MANIFEST={manifest.path}", f"NATIVE_EVIDENCE_INDEX={index}",
                 f"NATIVE_MANIFEST_SHA256={digest}"],
                 output, "native", env, timeout=3600)
            evidence = Path(index.read_text().strip())
            outcome = json.loads((evidence / "outcome.json").read_text())
            if (file_digest(manifest.path) != digest or not isinstance(outcome, dict) or outcome.get("classification") != "passed"
                    or outcome.get("xcodebuild_exit_code") != 0):
                raise ValueError("Real-model acceptance did not pass with the reviewed manifest.")
            stages["native"] = {"manifest_sha256": digest,
                                "summary": counters(json.loads((evidence / "test-summary.json").read_text()), 1)}
            verify_evidence(receipt, identity)
        if candidate() != identity:
            raise ValueError("The release candidate changed during E2E validation.")
        status = 0
    except (OSError, subprocess.SubprocessError, ValueError, RuntimeError) as error:
        receipt["detail"] = str(error)
        status = 1
    if status == 0 and not args.contract_only:
        write_text_atomic(output / EVIDENCE_NAME, json.dumps(receipt, indent=2) + "\n")
        print(f"Release E2E passed: {output / EVIDENCE_NAME}")
    else:
        write_text_atomic(output / "outcome.json", json.dumps(receipt, indent=2) + "\n")
        print(receipt.get("detail", "Pinned-engine contract passed."), file=sys.stderr if status else sys.stdout)
    return status


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, subprocess.SubprocessError, OSError) as error:
        raise SystemExit(str(error))
