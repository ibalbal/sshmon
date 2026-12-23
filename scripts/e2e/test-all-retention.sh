#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
unset TEST_ALL_KEEP_RUNS

prune() {
  python3 -B "$root/scripts/lib/test_all_retention.py" "$scratch"
}

live="20261202-120000-$$"
for day in {01..15}; do
  run="202612$day-120000-999999"
  if [[ "$day" == 02 ]]; then run="$live"; fi
  mkdir -p "$run/logs"
  touch "$run/logs/output"
done
ln -s "$run" latest

prune
expected=("$live" 202612{06..15}-120000-999999 latest)
actual=(*)
[[ "${actual[*]}" == "${expected[*]}" && "$(readlink latest)" == "$run" ]]

# A run-shaped link or file must neither count towards the limit nor be removed.
mkdir other
ln -s other 20260101-120000-999999
touch 20270101-120000-999999
TEST_ALL_KEEP_RUNS=2 prune
[[ -L 20260101-120000-999999 && -f 20270101-120000-999999 && -d other ]]
[[ ! -e 20261213-120000-999999 && -d 20261214-120000-999999 ]]
[[ -f "$live/logs/output" && -f latest/logs/output ]]
echo "PASS test-all retention"
