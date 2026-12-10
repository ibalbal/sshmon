#!/usr/bin/env bash
# Native peer PTY over a non-LAN direct link. Set AIRTTY_E2E_PEER_NODE_ID.
# The peer must allow PTY access and have an unattended POSIX login shell.
# Set AIRTTY_E2E_CONTROL_SOCKET for netd. See lib/conn.sh for common options.

# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/lib/conn.sh" || {
    printf 'FAIL: cannot load conn.sh\n'
    exit 1
}
conn_run mesh-direct AIRTTY_E2E_PEER_NODE_ID
