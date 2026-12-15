"""Fail if any CREATE MATERIALIZED VIEW in the repo lacks the DEFINER clause.

Why: an MV without `DEFINER = clickstack_mv_definer SQL SECURITY DEFINER` runs with
the inserting user's rights. The insert-only clickstack_ingest user can't SELECT the
source columns, so the base rows land, the MV push fails, and agent retries duplicate
base rows (COMMON.md §9). This bit us once in K3; the check is cheap.

Usage: python3 common/scripts/lint_mv_definer.py [root]   (exit 1 on any violation)
"""
import re
import sys
from pathlib import Path

# Statement = text from CREATE MATERIALIZED VIEW up to the next ';'. Comment lines are
# stripped first so commented-out examples aren't checked.
MV_RE = re.compile(r"CREATE\s+MATERIALIZED\s+VIEW\b[^;]*", re.IGNORECASE)
DEFINER_RE = re.compile(r"DEFINER\s*=\s*\S+\s+SQL\s+SECURITY\s+DEFINER", re.IGNORECASE)
GLOBS = ("**/*.sql", "**/*.sql.j2", "**/*.json")


def strip_comments(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("--"))


def check(root: Path) -> list[str]:
    bad = []
    for pattern in GLOBS:
        for path in sorted(root.glob(pattern)):
            if any(part in {".git", "node_modules"} for part in path.parts):
                continue
            text = strip_comments(path.read_text(errors="ignore"))
            for m in MV_RE.finditer(text):
                if not DEFINER_RE.search(m.group(0)):
                    name = m.group(0).split()[3:6]
                    bad.append(f"{path.relative_to(root)}: {' '.join(name)}")
    return bad


if __name__ == "__main__":
    root = Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
    violations = check(root)
    for v in violations:
        print("MISSING DEFINER:", v)
    print(f"{len(violations)} violation(s)")
    sys.exit(1 if violations else 0)
