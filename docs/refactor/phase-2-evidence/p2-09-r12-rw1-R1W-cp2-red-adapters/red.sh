#!/bin/bash
# usage: red.sh <pkg> <run-regex> <file>... ; files are paths relative to mesh/ in the worktree
set -u
S=/private/tmp/claude-501/s/992969116150/scratchpad
W=/Users/y/data/ios/sshmon-wt/p2-09
pkg=$1; run=$2; shift 2
rm -rf $S/cp2red && mkdir -p $S/cp2red && cp -R $S/cp2-base-mesh $S/cp2red/mesh
for f in "$@"; do
  if [[ "$f" == *=* ]]; then src=${f%%=*}; dst=${f#*=}; cp "$src" "$S/cp2red/mesh/$dst"; else cp "$W/mesh/$f" "$S/cp2red/mesh/$f"; fi
done
cd $W && source scripts/lib/go-toolchain.sh && sshmon_use_go_toolchain "$PWD" >/dev/null && cd $S/cp2red/mesh
go test -count=1 -v -run "$run" "./$pkg" 2>&1
