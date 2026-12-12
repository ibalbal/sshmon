#!/usr/bin/env bash
# Native peer PTY over relay. To force relay even when direct paths work, start
# local netd with AIRTTY_DEBUG_RELAY_ONLY=1 (debug only, see mesh/README.md).
# Set AIRTTY_E2E_PEER_NODE_ID and AIRTTY_E2E_RELAY_VIA (expected relay region ID).
# The peer must allow PTY access and have an unattended POSIX login shell.
# Set AIRTTY_E2E_CONTROL_SOCKET for netd. See lib/conn.sh for common options.

# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/lib/conn.sh" || {
    printf 'FAIL: cannot load conn.sh\n'
    exit 1
}
conn_run mesh-relay AIRTTY_E2E_PEER_NODE_ID AIRTTY_E2E_RELAY_VIA
