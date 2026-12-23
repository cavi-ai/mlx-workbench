import os
import re
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]

# Supplies pip-audit reports while running the real report validator.
STUB = """#!{python}
import json
import os
import sys

args = sys.argv[1:]
if args[:2] != ["-m", "pip_audit"]:
    os.execv(sys.executable, [sys.executable, *args])
if "--version" in args:
    print("pip-audit " + os.environ["STUB_PIP_AUDIT_VERSION"])
    sys.exit(0)
audited = [args[index + 1] for index, value in enumerate(args) if value == "-r"]
known_finding = dict(id="GHSA-rr9w-vmjp-9cg9", fix_versions=[])
findings = [known_finding]
if any(os.path.basename(path).startswith("vulnerable") for path in audited):
    findings.append(dict(id="GHSA-unexpected", fix_versions=["13.0.1"]))
print(json.dumps(dict(dependencies=[dict(name="pillow", version="13.0.0", vulns=findings)])))
sys.exit(1)
"""


class PipAuditTargetTests(unittest.TestCase):
    def run_audit(self, *lock_names):
        pin = re.search(r"^pip-audit==(\S+)$", (ROOT / "requirements.txt").read_text(), re.MULTILINE).group(1)
        with TemporaryDirectory() as directory:
            root = Path(directory)
            locks = [root / name for name in lock_names]
            for lock in locks:
                lock.write_text("")
            stub = root / "python"
            stub.write_text(STUB.format(python=sys.executable))
            stub.chmod(0o755)
            result = subprocess.run(
                ["make", "--no-print-directory", "-o", "venv", "pip-audit", f"VENV_PY={stub}", f"RUN_DIR={root}",
                 "BACKEND_LOCKS=" + " ".join(str(lock) for lock in locks)],
                cwd=ROOT, env=dict(os.environ, STUB_PIP_AUDIT_VERSION=pin),
                capture_output=True, text=True, timeout=60,
            )
        return result

    def test_every_backend_lock_is_audited_after_a_failure(self):
        result = self.run_audit("vulnerable.lock", "other.lock")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("vulnerable.lock pillow==13.0.0 GHSA-unexpected", result.stderr)
        self.assertIn("/other.lock\n", result.stdout)

    def test_existing_engine_policy_applies_to_runtime_and_backends(self):
        result = self.run_audit("backend.lock")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("GHSA-rr9w-vmjp-9cg9", result.stdout)
        self.assertIn("runtime, backend.lock", result.stdout)


if __name__ == "__main__":
    unittest.main()
