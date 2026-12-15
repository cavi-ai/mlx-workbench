from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import signal
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
import urllib.error
import urllib.request
from unittest.mock import Mock, call, patch

from mlx_workbench import __version__
from scripts import release_candidate as candidate
from scripts import release_e2e as e2e


def summary(count):
    return dict(result="Passed", totalTestCount=count, passedTests=count,
                failedTests=0, skippedTests=0, expectedFailures=0)


class ReleaseCandidateTests(unittest.TestCase):
    def test_capture_cleans_up_children_after_the_leader_exits(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            timeout = subprocess.TimeoutExpired(["fixture"], 1)
            with patch.object(candidate.subprocess, "Popen") as popen, patch.object(candidate.os, "killpg") as kill:
                process = popen.return_value.__enter__.return_value
                process.pid = 123
                process.wait.side_effect = [timeout, -signal.SIGTERM, -signal.SIGTERM]
                with self.assertRaises(subprocess.TimeoutExpired) as error:
                    candidate.capture(["fixture"], cwd=root, env={}, log_path=root / "capture.log", timeout=1)
                self.assertIs(error.exception, timeout)
                self.assertEqual(kill.call_args_list, [call(123, signal.SIGTERM), call(123, signal.SIGKILL)])

    def test_candidate_gate_requires_one_pass_without_skips_or_failures(self):
        passed = summary(1)
        candidate.validate_summary(passed)
        for key, value in [("result", "Failed"), ("passedTests", 0), ("passedTests", True),
                           ("totalTestCount", 0), ("skippedTests", 1),
                           ("failedTests", 1), ("expectedFailures", 1)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                candidate.validate_summary({**passed, key: value})
        with self.assertRaises(ValueError):
            candidate.validate_summary({})

    def test_download_server_serves_only_the_selected_artifact(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            dmg = root / "candidate.dmg"
            dmg.write_bytes(b"disk-image")
            (root / "private.txt").write_text("private")
            with candidate.serve_artifact(dmg) as url:
                with urllib.request.urlopen(url, timeout=2) as response:
                    self.assertEqual(response.read(), b"disk-image")
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    urllib.request.urlopen(url.replace("candidate.dmg", "private.txt"), timeout=2)
                self.assertEqual(caught.exception.code, 404)
                caught.exception.close()


class ReleaseE2ETests(unittest.TestCase):
    identity = {"commit": "a" * 40, "engine_revision": "b" * 40, "version": __version__}

    def test_stable_release_gate_requires_matching_native_and_contract_evidence(self):
        stages = {"python_contract": "passed", "swift_contract": summary(e2e.CONTRACT_CASES),
                  "native": {"manifest_sha256": "c" * 64, "summary": summary(1)}}
        receipt = {"schema": 1, **self.identity, "stages": stages}
        e2e.verify_evidence(receipt, self.identity)
        # The CLI and policy tests alone omit the serving-key round trip.
        with self.assertRaises(ValueError):
            e2e.verify_evidence({**receipt, "stages": {**stages, "swift_contract": summary(2)}}, self.identity)
        for key in self.identity:
            with self.subTest(key=key), self.assertRaises(ValueError):
                e2e.verify_evidence({**receipt, key: "old"}, self.identity)
        for key in stages:
            with self.subTest(stage=key), self.assertRaises(ValueError):
                e2e.verify_evidence({**receipt, "stages": {k: v for k, v in stages.items() if k != key}}, self.identity)
        for invalid in (None, [], {**receipt, "stages": None}, {**receipt, "schema": True}):
            with self.subTest(receipt=invalid), self.assertRaises(ValueError):
                e2e.verify_evidence(invalid, self.identity)

    def test_gate_requires_an_absolute_manifest_before_running_tests(self):
        for argv in ([], ["--manifest", ""], ["--manifest", "relative.json"]):
            with self.subTest(argv=argv), patch.object(e2e, "candidate") as identify, redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as error:
                    e2e.main(argv)
                self.assertEqual(error.exception.code, 2)
                identify.assert_not_called()

    def test_only_a_complete_unchanged_run_writes_release_evidence(self):
        for mode in ("full", "contract-only", "native-skipped", "candidate-changed"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as directory:
                root = Path(directory).resolve()
                manifest = root / "runtime.json"
                manifest.write_text("{}")
                native = root / "native"
                native.mkdir()
                (native / "outcome.json").write_text(json.dumps({"classification": "passed", "xcodebuild_exit_code": 0}))
                (native / "test-summary.json").write_text(json.dumps(
                    {**summary(1), "skippedTests": int(mode == "native-skipped")}))
                last_identity = {**self.identity, "commit": "d" * 40} if mode == "candidate-changed" else self.identity

                def run(argv, output, name, _env, **_kwargs):
                    if name == "native":
                        self.assertIn(f"NATIVE_MANIFEST_SHA256={candidate.file_digest(manifest)}", argv)
                        (output / "native-evidence-path.txt").write_text(str(native))

                args = ["--contract-only"] if mode == "contract-only" else ["--manifest", str(manifest)]
                with patch.multiple(e2e, REPO=root, candidate=Mock(side_effect=[self.identity, last_identity]),
                                    run=Mock(side_effect=run),
                                    load_manifest=Mock(return_value=SimpleNamespace(path=manifest, agent_home=e2e.ENGINE.resolve())),
                                    command_output=Mock(return_value=json.dumps(summary(e2e.CONTRACT_CASES)))), \
                        redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    self.assertEqual(e2e.main(args), int(mode not in ("full", "contract-only")))
                run_dir, = (root / ".run/release-e2e").iterdir()
                receipt = run_dir / e2e.EVIDENCE_NAME
                self.assertEqual(receipt.is_file(), mode == "full")
                if mode == "full":
                    e2e.verify_evidence(json.loads(receipt.read_text()), self.identity)
                else:
                    self.assertTrue((run_dir / "outcome.json").is_file())
