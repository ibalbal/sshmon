#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Scan entire files so qualification, type annotations and arguments may wrap.
python3 -B - <<'PY'
from pathlib import Path
import re
import sys

roots = ("App", "Packages/SSHMonKit/Sources", "Packages/SSHMonKit/Tests",
         "Packages/SSHMonKit/Benchmarks", "Packages/SwiftTerm/Sources")
owner = Path("Packages/SSHMonKit/Sources/SSHMonShared/AirTTYDataRoot.swift")
forbidden = re.compile(r"""
    \b(?:defaults|storage)\s*:\s*AirTTYPreferences\??\s*=
  | \bUserDefaults\s*(?:\.\s*(?:standard|globalDomain|init)\b|\()
  | \.\s*applicationSupportDirectory\b
  | @AppStorage\b
  | \bUserDefaults\??\s*=\s*\.\s*standard\b
  | \b(?:defaults|storage)\s*:\s*\.\s*standard\b
  | \b(?:macCredentialsKeychainService|iosSecretsKeychainService)\b
  | \b(?:macBundleID|iosBundleID)\s*(?:\)\s*|\+\s*")\.(?:credentials|secrets)\b
  | \b(?:CredentialsStore|SSHMaterialStorage)\s*\(\s*\)
  | --shared-snapshot-directory\b
  | \bsharedDirectory\s*:
  | com\.airtty\.(?:mac\.credentials|ios\.secrets)\b
""", re.VERBOSE)
failed = False
for root in roots:
    directory = Path(root)
    if not directory.is_dir():
        sys.exit(f"Missing source directory: {directory}")
    for path in sorted(directory.rglob("*.swift")):
        if path == owner:
            continue
        source = path.read_text(encoding="utf-8")
        for hit in forbidden.finditer(source):
            line = source.count("\n", 0, hit.start()) + 1
            print(f"{path}:{line}: {' '.join(hit.group().split())}")
            failed = True
if failed:
    sys.exit("FAIL: inject storage from AirTTYDataRoot")
print("PASS: AirTTY data isolation")
PY
