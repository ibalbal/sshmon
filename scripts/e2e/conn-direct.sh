#!/usr/bin/env bash
# A reachable public SSH host. Set AIRTTY_E2E_HOST and AIRTTY_E2E_USER.
# Set AIRTTY_E2E_CONTROL_SOCKET for netd. See lib/conn.sh for common options.

# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/lib/conn.sh" || {
    printf 'FAIL: cannot load conn.sh\n'
    exit 1
}
conn_run direct AIRTTY_E2E_HOST AIRTTY_E2E_USER
