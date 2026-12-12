#!/usr/bin/env bash
# Build the same daemon and loopback SSH server as ConnectionNetdIntegrationTests.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="$ROOT/.build/netd-fixture"
export GOPATH="$ROOT/.build/gopath"
export GOMODCACHE="$GOPATH/pkg/mod" GOCACHE="$ROOT/.build/gocache"
export GOTMPDIR="$out"
mkdir -p "$out"

cd "$ROOT/mesh"
go build -mod=readonly -o "$out/sshmon-netd" ./netd/cmd/sshmon-netd
go build -mod=readonly -o "$out/connection-ssh" ../Packages/SSHMonKit/Tests/Fixtures/connection-ssh.go
echo "Built sshmon-netd and connection-ssh in $out"
