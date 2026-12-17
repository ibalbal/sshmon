#!/usr/bin/env bash
# Build the same daemon and loopback SSH server as ConnectionNetdIntegrationTests from the current
# source. Usage: build-netd-fixture.sh [output dir] (default .build/netd-fixture). test-all.sh builds
# into its run directory so the App tests always use binaries from that run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:-$ROOT/.build/netd-fixture}"
# shellcheck source=lib/go-toolchain.sh
source "$ROOT/scripts/lib/go-toolchain.sh"
sshmon_use_go_toolchain "$ROOT"
export GOPATH="$ROOT/.build/gopath"
export GOMODCACHE="$GOPATH/pkg/mod" GOCACHE="$ROOT/.build/gocache"
export GOTMPDIR="$out"
mkdir -p "$out"

cd "$ROOT/mesh"
go build -mod=readonly -o "$out/sshmon-netd" ./netd/cmd/sshmon-netd
go build -mod=readonly -o "$out/connection-ssh" ../Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go
echo "Built sshmon-netd and connection-ssh in $out"
shasum -a 256 "$out/sshmon-netd" "$out/connection-ssh"
