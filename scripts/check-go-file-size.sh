#!/usr/bin/env bash
# Limit non-test Go files to 500 lines and prevent growth of legacy files.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

exec python3 -B - "$ROOT" <<'PYEOF'
from pathlib import Path
import sys


root = Path(sys.argv[1])
mesh = root / "mesh"
allowlist = root / "scripts/go-file-size-allowlist.txt"
limit = 500

if not mesh.is_dir():
    sys.exit(f"error: directory not found: {mesh}")

legacy_limits = {}
for line_number, line in enumerate(allowlist.read_text(encoding="utf-8").splitlines(), 1):
    entry = line.strip()
    if not entry or entry.startswith("#"):
        continue
    try:
        path, count = entry.rsplit(maxsplit=1)
        maximum = int(count)
        if maximum <= limit or path in legacy_limits:
            raise ValueError
    except ValueError:
        sys.exit(f"error: {allowlist.relative_to(root)}:{line_number}: invalid or duplicate entry: {entry}")
    legacy_limits[path] = maximum

scanned = 0
legacy = 0
violations = 0
for source in sorted(mesh.rglob("*.go")):
    if source.name.endswith("_test.go") or not source.is_file():
        continue
    scanned += 1
    path = source.relative_to(root).as_posix()
    with source.open("rb") as contents:
        lines = sum(1 for _ in contents)
    maximum = legacy_limits.pop(path, limit)
    if lines > maximum:
        print(f"{path}: {lines} lines exceeds {maximum}-line limit", file=sys.stderr)
        violations += 1
    elif maximum > limit and lines < maximum:
        # Ratchet: a legacy file that shrank must lower its recorded ceiling so it cannot regrow.
        hint = "remove the entry" if lines <= limit else f"lower the entry to {lines}"
        print(f"{path}: shrank to {lines} lines; {hint} in {allowlist.relative_to(root)}", file=sys.stderr)
        violations += 1
    elif lines > limit:
        legacy += 1

for path in sorted(legacy_limits):
    print(f"{path}: listed in {allowlist.relative_to(root)} but no longer exists; remove the entry", file=sys.stderr)
    violations += 1

if violations:
    sys.exit(f"FAIL: {violations} Go file(s) exceed their line limit ({scanned} scanned).")

print(f"PASS: Go file size limits ({scanned} non-test files scanned, {legacy} legacy exceptions).")
PYEOF
