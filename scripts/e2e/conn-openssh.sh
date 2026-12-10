#!/usr/bin/env bash
# Set AIRTTY_E2E_HOST and AIRTTY_E2E_USER. Select a real Q28 fallback trigger,
# e.g. AIRTTY_E2E_SSH_CONFIG_ALIAS for GSSAPI or an unmanaged ProxyJump,
# or AIRTTY_E2E_IDENTITY_FILE for a security key. Expected route kind defaults
# to direct. Set AIRTTY_E2E_OPENSSH_KIND=lan or jump if applicable.
# For jump, also set AIRTTY_E2E_EXPECT_VIA to a JSON string array of the hops.
# Set AIRTTY_E2E_CONTROL_SOCKET for netd. See lib/conn.sh for common options.

# shellcheck source-path=SCRIPTDIR
source "$(dirname "${BASH_SOURCE[0]}")/lib/conn.sh" || {
    printf 'FAIL: cannot load conn.sh\n'
    exit 1
}
conn_run openssh AIRTTY_E2E_HOST AIRTTY_E2E_USER
