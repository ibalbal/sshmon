#!/usr/bin/env bash
# SSH to a public host with TUN active. Set AIRTTY_E2E_HOST, AIRTTY_E2E_USER,
# and AIRTTY_E2E_INTERFACE (the expected physical interface, e.g. en0).
# The library records and compares the full read-only route table snapshots.
# Set AIRTTY_E2E_CONTROL_SOCKET for netd. See lib/conn.sh for common options.

# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/lib/conn.sh" || {
    printf 'FAIL: cannot load conn.sh\n'
    exit 1
}
conn_run bypass-tun AIRTTY_E2E_HOST AIRTTY_E2E_USER AIRTTY_E2E_INTERFACE
