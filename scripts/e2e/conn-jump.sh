#!/usr/bin/env bash
# SSH via one or more bastions. Set AIRTTY_E2E_HOST, AIRTTY_E2E_USER, and
# AIRTTY_E2E_JUMP_CHAIN (JSON array of {host, port, username, authMethod},
# plus optional privateKeyPath or password). Order the hops outermost first.
# Set AIRTTY_E2E_CONTROL_SOCKET for netd. See lib/conn.sh for common options.

# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/lib/conn.sh" || {
    printf 'FAIL: cannot load conn.sh\n'
    exit 1
}
conn_run jump AIRTTY_E2E_HOST AIRTTY_E2E_USER AIRTTY_E2E_JUMP_CHAIN
