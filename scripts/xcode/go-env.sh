#!/bin/bash
# Shared Go toolchain discovery for Xcode Run Script phases (sourced, not executed).
# Exports PATH, GOCACHE, GOPATH/GOMODCACHE (offline module cache when present) or GOPROXY.

SRCROOT="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export SRCROOT

export PATH="/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:/opt/local/bin:$HOME/go/bin:$HOME/.local/bin:$HOME/.asdf/shims:$HOME/.local/share/mise/shims:$PATH"
# shellcheck source=../lib/go-toolchain.sh
source "$SRCROOT/scripts/lib/go-toolchain.sh"
# Callers test SSHMON_GO_MISSING: some fall back to prebuilt binaries, the rest fail with its message.
SSHMON_GO_MISSING=""
sshmon_use_go_toolchain "$SRCROOT" || SSHMON_GO_MISSING=1
export SSHMON_GO_MISSING

# --no-optional-locks: never take .git/index.lock while Xcode/IDE git integrations run.
common_git_dir="$(git --no-optional-locks -C "$SRCROOT" rev-parse --git-common-dir 2>/dev/null || echo "")"
main_repo_root=""
if [[ -n "$common_git_dir" ]]; then
  main_repo_root="$(cd "$SRCROOT" && cd "$common_git_dir/.." 2>/dev/null && pwd || echo "")"
fi
export main_repo_root

sshmon_configure_go_env() {
  if [[ -d "$SRCROOT/.build/gocache" && -w "$SRCROOT/.build/gocache" ]]; then
    export GOCACHE="$SRCROOT/.build/gocache"
  else
    # Persistent per-DerivedData cache: incremental cgo builds survive across Xcode builds.
    export GOCACHE="${OBJROOT:-${DERIVED_FILE_DIR:-$SRCROOT/.build}}/go-cache"
    mkdir -p "$GOCACHE"
  fi
  if [[ -d "$SRCROOT/.build/gopath/pkg/mod" ]]; then
    export GOSUMDB="${GOSUMDB:-off}"
    export GOPATH="$SRCROOT/.build/gopath" GOMODCACHE="$SRCROOT/.build/gopath/pkg/mod"
  elif [[ -n "$main_repo_root" && -d "$main_repo_root/.build/gopath/pkg/mod" ]]; then
    export GOSUMDB="${GOSUMDB:-off}"
    export GOPATH="$main_repo_root/.build/gopath" GOMODCACHE="$main_repo_root/.build/gopath/pkg/mod"
  else
    export GOPROXY="${GOPROXY:-https://proxy.golang.org|https://goproxy.cn|https://mirrors.aliyun.com/goproxy/|direct}"
  fi
}

# Prints the first Go/cgo source under mesh/ newer than $1 (empty when up to date).
sshmon_go_sources_newer_than() {
  find "$SRCROOT/mesh" \( -name node_modules -o -name web -o -name bin \) -prune -o -type f \
    \( -name '*.go' -o -name 'go.mod' -o -name 'go.sum' -o -name '*.c' -o -name '*.h' -o -name '*.m' \) \
    -newer "$1" -print -quit 2>/dev/null
}
