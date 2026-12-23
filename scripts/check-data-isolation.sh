#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Include host tests, previews and verification tools. Multi-line matching also
# catches qualified and contextual uses split across lines.
pattern='\b(defaults|storage)\s*:\s*AirTTYPreferences\??\s*=|\bUserDefaults\s*(\.\s*(standard|globalDomain|init)\b|\()|\.\s*applicationSupportDirectory\b|@AppStorage\b|\bUserDefaults\??\s*=\s*\.\s*standard\b|\b(defaults|storage)\s*:\s*\.\s*standard\b'
if rg --no-ignore -n -U -g '*.swift' -g '!Packages/SSHMonKit/Sources/SSHMonShared/AirTTYDataRoot.swift' \
    "$pattern" App Packages/SSHMonKit/Sources Packages/SSHMonKit/Tests Packages/SSHMonKit/Benchmarks; then
    echo 'FAIL: inject the data root or its preferences instead of accessing a default store'
    exit 1
else
    status=$?
    [[ $status == 1 ]] || exit "$status"
fi
echo 'PASS: AirTTY data isolation'
