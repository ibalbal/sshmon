#!/bin/bash
set -euo pipefail
TASK_DIR="$(cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$TASK_DIR"
mkdir -p ../build ../.build/channel-go-cache
export GOCACHE="$TASK_DIR/../.build/channel-go-cache"
export GOTOOLCHAIN=local
go build -trimpath -o ../build/sshmon-channel ./cmd/sshmon-channel
echo '已生成 build/sshmon-channel'
