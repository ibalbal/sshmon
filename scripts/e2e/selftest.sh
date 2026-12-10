#!/usr/bin/env bash
# Run direct and OpenSSH scenarios against a local testkit SSH server and
# temporary netd. The OpenSSH case runs when /usr/bin/ssh is executable.

fail() {
    printf 'FAIL: %s\n' "$1"
    exit 1
}

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || fail "cannot locate the repository"
scratch=$(mktemp -d /tmp/airtty-e2e.XXXXXX) || fail "cannot create temporary state"
trap 'rm -rf "$scratch"' EXIT
cd "$root/mesh" || fail "cannot enter mesh"

# Share the repository build caches without requiring a global Go profile.
export GOSUMDB=${GOSUMDB:-off} GOTOOLCHAIN=${GOTOOLCHAIN:-local} GOFLAGS=${GOFLAGS:--mod=mod}
export GOPATH=${GOPATH:-"$root/.build/gopath"}
export GOMODCACHE=${GOMODCACHE:-"$GOPATH/pkg/mod"} GOCACHE=${GOCACHE:-"$root/.build/gocache"}
export AIRTTY_E2E_SELFTEST_DIR="$scratch" AIRTTY_E2E_SELFTEST_SCRIPTS="$root/scripts/e2e"

if [[ -x /usr/bin/ssh ]]; then
    go build -o "$scratch/netd" ./netd/cmd/sshmon-netd || fail "cannot build the netd OpenSSH helper"
fi
go test -count=1 -run '^TestConnScripts$' -v ./internal/testkit/e2e || fail "connection scripts selftest"
printf 'PASS\n'
