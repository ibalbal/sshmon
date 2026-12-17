#!/usr/bin/env bash
# Shared Go toolchain selection (sourced, not executed).
#
# mesh/go.mod's `go` directive is the single source of truth for the Go release this repository
# builds with. sshmon_use_go_toolchain finds an installed toolchain of that same major.minor
# release, puts it first on PATH and pins GOTOOLCHAIN=local, so builds never fall back to a
# different global `go` and never download a toolchain on their own.
#
# Lookup order: $SSHMON_GO_BIN (a bin directory), Homebrew go@<major.minor> (Apple silicon, then
# Intel), ~/sdk/go<major.minor>.*, ~/go/sdk/go<major.minor>.*, then `go` already on PATH.
# Install with: brew install go@<major.minor>

sshmon_required_go_release() {
  local root="$1"
  awk '$1 == "go" { split($2, v, "."); print v[1] "." v[2]; exit }' "$root/mesh/go.mod"
}

sshmon_go_release_of() {
  "$1/go" env GOVERSION 2>/dev/null | sed -E 's/^go([0-9]+\.[0-9]+).*/\1/'
}

sshmon_use_go_toolchain() {
  local root="$1" want candidate path_go
  want="$(sshmon_required_go_release "$root")"
  if [[ -z "$want" ]]; then
    echo "error: cannot read the go directive from $root/mesh/go.mod" >&2
    return 1
  fi

  local candidates=()
  [[ -n "${SSHMON_GO_BIN:-}" ]] && candidates+=("$SSHMON_GO_BIN")
  candidates+=("/opt/homebrew/opt/go@$want/bin" "/usr/local/opt/go@$want/bin")
  for candidate in "$HOME"/sdk/go"$want".*/bin "$HOME"/go/sdk/go"$want".*/bin; do
    candidates+=("$candidate")
  done
  if path_go="$(command -v go 2>/dev/null)"; then
    candidates+=("$(dirname "$path_go")")
  fi

  for candidate in "${candidates[@]}"; do
    [[ -x "$candidate/go" ]] || continue
    if [[ "$(GOTOOLCHAIN=local sshmon_go_release_of "$candidate")" == "$want" ]]; then
      export PATH="$candidate:$PATH" GOTOOLCHAIN=local
      return 0
    fi
  done

  echo "error: Go $want is required by mesh/go.mod but no Go $want toolchain was found." >&2
  echo "       Install it with: brew install go@$want   (or set SSHMON_GO_BIN to its bin directory)" >&2
  return 1
}
