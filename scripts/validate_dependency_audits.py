"""Apply the pinned MLX Agent audit policy to Workbench's dependency reports."""

from pathlib import Path
import sys


ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "vendor" / "mlx-agent"
ENGINE_POLICY = ENGINE / "scripts" / "validate_backend_audits.py"
sys.path.insert(0, str(ENGINE_POLICY.parent))
from validate_backend_audits import validate


def sources():
    for name in ("src", "providers", "skills", "scripts"):
        for path in (ENGINE / name).rglob("*.py"):
            if path != ENGINE_POLICY:
                yield path
    for name in ("mlx_workbench", "scripts"):
        yield from (ROOT / name).rglob("*.py")
    yield from (ROOT / "mlx-mac" / "mlx-mac").rglob("*.swift")


if __name__ == "__main__":
    reports, *requirements = map(Path, sys.argv[1:])
    errors = validate(reports, requirements, sources())
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(int(bool(errors)))
