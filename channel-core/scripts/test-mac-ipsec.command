#!/bin/bash
set -euo pipefail
TASK_DIR="$(cd -- "$(dirname -- "$0")/.." && pwd)"
CHANNEL_BINARY="$TASK_DIR/../build/sshmon-channel"
if [[ ! -x "$CHANNEL_BINARY" ]]; then
  echo '请先运行 channel-core/scripts/build.sh 编译探针。'
  exit 1
fi
echo 'SSHMon Cisco IPSec 通道核心测试（实验原型）'
echo '系统 VPN 配置保持原样；凭据仅在本机隐藏输入。'
echo '需要：组共享密钥、XAuth 密码、通道内服务器 IP。'
echo
TASK_STATUS=0
"$CHANNEL_BINARY" probe --mac-service "${1:-Pi}" --timeout 45s || TASK_STATUS=$?
echo
echo "测试已结束，退出码：$TASK_STATUS。请把结果发回，勿发送凭据。"
read -r -p '按回车关闭…' _
exit "$TASK_STATUS"
