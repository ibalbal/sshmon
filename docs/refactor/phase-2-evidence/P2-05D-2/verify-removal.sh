#!/bin/bash
set -eu
absent() {
    echo "rg -n '$1' ${*:2}"
    if rg -n "$@"; then exit 1; else test $? = 1; fi
    echo '0 matches'
}
absent 'detachRemoteTab|detachLocalPTYSession|restoreLocalTab|let standaloneSessionCount:|private var standaloneSessions:|private func standaloneCount|fallbackMenuHostID|WorkbenchSidebarSessionRow|emptyTerminalsHintRow|terminalsHeader|ForgetDecision|confirmForget(RemoteTab|LocalSession)|forgetRemoteTab(History|Terminating)|forgetLocalPTYSession(Terminating|History)|requestForget(RemoteTab|LocalPTYSession)|onForgetRequested|onDetachRequested|sshmon(Forget|Detach)Session|forgetSessionRequested|detachSessionRequested|reconnectDisconnectedPanes|reconnectTab:|retryForgetFailedPane|onRetryForgetRequested' App/macOS App/Tests/SSHMonAppTests -g '*.swift' -g '!**/Mesh/**'
absent '结束进程并删除|结束进程并忘记' App/macOS -g '*.swift' -g '!**/Mesh/**'
