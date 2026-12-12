#!/bin/bash
# Step runner and run record for scripts/test-all.sh (sourced; bash 3.2 compatible).
#
# Every run gets a unique directory .build/test-all/<timestamp>-<pid>/ with meta.txt, steps.tsv,
# source snapshots, per-step logs, parsed results and summary.txt. The EXIT trap always renders
# the summary: on success, on a failed step, on a script error and after INT/TERM.
#
# Each step runs as a background job in its own process group (set -m) so that INT/TERM reach the
# script immediately; the handler terminates the running step's whole process group, records it
# as INTERRUPTED and exits 128+signal.
#
# Caller contract: ROOT is set; ta_plan_step registers steps in order (name + function); the caller
# marks selections with ta_select, writes metadata with ta_meta, then calls ta_run_plan.

TA_REPORT=(python3 -B "$ROOT/scripts/lib/test_all_report.py")
TA_NAMES=()
TA_FUNCS=()
TA_SELECTED=()
TA_STATUS=()
TA_RC=()
TA_BEGIN=()
TA_END=()
TA_CHILD=""
TA_CURRENT=""
TA_INTERRUPTED=""
RUN_DIR=""

ta_epoch() { date '+%s'; }

ta_meta() {
  # ta_meta key value — values are single-line.
  printf '%s=%s\n' "$1" "$(printf '%s' "$2" | tr '\n\t' '  ')" >>"$RUN_DIR/meta.txt"
}

ta_init_run() {
  local base="$ROOT/.build/test-all" stamp
  stamp="$(date '+%Y%m%d-%H%M%S')-$$"
  mkdir -p "$base"
  RUN_DIR="$base/$stamp"
  mkdir "$RUN_DIR"
  mkdir "$RUN_DIR/logs" "$RUN_DIR/results"
  ln -sfn "$stamp" "$base/latest"
  : >"$RUN_DIR/meta.txt"
  ta_meta start_epoch "$(ta_epoch)"
  trap 'ta_on_signal INT' INT
  trap 'ta_on_signal TERM' TERM
  trap 'ta_on_exit' EXIT
  echo "test-all run directory: $RUN_DIR"
}

ta_plan_step() {
  TA_NAMES+=("$1")
  TA_FUNCS+=("$2")
  TA_SELECTED+=(0)
  TA_STATUS+=("NOT-RUN")
  TA_RC+=("")
  TA_BEGIN+=("")
  TA_END+=("")
}

ta_step_index() {
  local i
  for ((i = 0; i < ${#TA_NAMES[@]}; i++)); do
    if [[ "${TA_NAMES[$i]}" == "$1" ]]; then
      printf '%s' "$i"
      return 0
    fi
  done
  echo "error: unknown step '$1'" >&2
  return 1
}

ta_select() {
  local i
  i="$(ta_step_index "$1")"
  TA_SELECTED[$i]=1
}

ta_is_selected() {
  local i
  i="$(ta_step_index "$1")"
  [[ "${TA_SELECTED[$i]}" == 1 ]]
}

# Steps that finished (PASS or FAIL), comma separated, for the required-test check.
ta_finished_steps() {
  local i out=""
  for ((i = 0; i < ${#TA_NAMES[@]}; i++)); do
    case "${TA_STATUS[$i]}" in
      PASS|FAIL) out="${out}${out:+,}${TA_NAMES[$i]}" ;;
    esac
  done
  printf '%s' "$out"
}

ta_run_step() {
  local i="$1" name="${TA_NAMES[$1]}" fn="${TA_FUNCS[$1]}" rc=0
  local log="$RUN_DIR/logs/$name.log"
  TA_CURRENT="$i"
  TA_STATUS[$i]="RUNNING"
  TA_BEGIN[$i]="$(ta_epoch)"
  echo "=================================================================="
  echo "[$name] started $(date '+%H:%M:%S') — log: $log"
  echo "=================================================================="
  # The job's process group id is its pid; stdin is detached so background groups never block on the TTY.
  ( "$fn" 2>&1 | tee "$log" ) </dev/null &
  TA_CHILD=$!
  wait "$TA_CHILD" || rc=$?
  TA_CHILD=""
  TA_END[$i]="$(ta_epoch)"
  TA_RC[$i]="$rc"
  if [[ "$rc" -eq 0 ]]; then
    TA_STATUS[$i]="PASS"
  else
    TA_STATUS[$i]="FAIL"
  fi
  TA_CURRENT=""
  echo "[$name] ${TA_STATUS[$i]} (exit $rc, $((TA_END[$i] - TA_BEGIN[$i]))s)"
}

ta_run_plan() {
  local i
  for ((i = 0; i < ${#TA_NAMES[@]}; i++)); do
    if [[ "${TA_SELECTED[$i]}" == 1 ]]; then
      ta_run_step "$i"
    else
      TA_STATUS[$i]="DESELECTED"
    fi
  done
}

ta_on_signal() {
  local sig="$1" rc=0
  TA_INTERRUPTED="$sig"
  # A second signal while the step is being stopped kills its process group outright.
  trap 'ta_kill_group KILL' INT TERM
  if [[ -n "$TA_CHILD" ]]; then
    echo "test-all: received SIG$sig, stopping step ${TA_NAMES[$TA_CURRENT]} (process group $TA_CHILD)" >&2
    ta_kill_group TERM
    wait "$TA_CHILD" || rc=$?
    TA_END[$TA_CURRENT]="$(ta_epoch)"
    TA_RC[$TA_CURRENT]="$rc"
    TA_STATUS[$TA_CURRENT]="INTERRUPTED"
    TA_CHILD=""
  fi
  if [[ "$sig" == INT ]]; then exit 130; fi
  exit 143
}

ta_kill_group() {
  if [[ -n "$TA_CHILD" ]] && kill -0 -- "-$TA_CHILD" 2>/dev/null; then
    kill "-$1" -- "-$TA_CHILD" || echo "test-all: could not signal process group $TA_CHILD" >&2
  fi
}

# Always runs last. Errors here are reported in the summary instead of aborting the handler.
ta_on_exit() {
  local rc=$? i verdict result render_rc=0 final
  set +e
  trap - INT TERM EXIT
  if [[ -z "$RUN_DIR" ]]; then
    exit "$rc"
  fi
  if [[ -n "$TA_INTERRUPTED" ]]; then
    ta_meta interrupted "SIG$TA_INTERRUPTED"
  elif [[ "$rc" -ne 0 && -z "$(ta_first_failure_rc)" ]]; then
    ta_meta script_error "test-all.sh exited $rc outside a step"
  fi
  "${TA_REPORT[@]}" snapshot "$ROOT" >"$RUN_DIR/source-end.txt"
  if [[ $? -ne 0 ]]; then
    : >"$RUN_DIR/source-end.txt"
    echo "test-all: end-of-run source snapshot failed" >&2
  fi
  : >"$RUN_DIR/steps.tsv"
  for ((i = 0; i < ${#TA_NAMES[@]}; i++)); do
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${TA_NAMES[$i]}" "${TA_STATUS[$i]}" "${TA_RC[$i]}" \
      "${TA_BEGIN[$i]}" "${TA_END[$i]}" "logs/${TA_NAMES[$i]}.log" >>"$RUN_DIR/steps.tsv"
  done
  final="$rc"
  if [[ "$final" -eq 0 ]]; then
    final="$(ta_first_failure_rc)"
    final="${final:-0}"
  fi
  ta_meta end_epoch "$(ta_epoch)"
  ta_meta step_exit_code "$final"
  # render prints "<verdict> <exit code>"; a clean step exit still fails when the verdict is FAIL (STALE).
  result="$("${TA_REPORT[@]}" render "$RUN_DIR")"
  render_rc=$?
  if [[ "$render_rc" -ne 0 || -z "$result" ]]; then
    [[ "$final" -ne 0 ]] || final=1
    verdict="FAIL"
    {
      echo "# AirTTY test-all summary"
      echo "运行目录: $RUN_DIR"
      echo "结论: FAIL"
      echo "退出码: $final"
      echo "summary 渲染失败（exit $render_rc），原始记录见 meta.txt、steps.tsv、logs/"
    } >"$RUN_DIR/summary.txt"
  else
    verdict="${result%% *}"
    final="${result##* }"
  fi
  echo "=================================================================="
  cat "$RUN_DIR/summary.txt"
  echo "=================================================================="
  echo "test-all: verdict $verdict, exit $final — $RUN_DIR/summary.txt"
  exit "$final"
}

ta_first_failure_rc() {
  local i
  for ((i = 0; i < ${#TA_NAMES[@]}; i++)); do
    if [[ "${TA_STATUS[$i]}" == FAIL || "${TA_STATUS[$i]}" == INTERRUPTED ]]; then
      printf '%s' "${TA_RC[$i]:-1}"
      return 0
    fi
  done
}

# ta_combine_rc <command rc> <parse rc> — a step fails with the command's real exit code; a clean
# command whose output cannot be parsed still fails, with the parser's code.
ta_combine_rc() {
  if [[ "$1" -ne 0 ]]; then return "$1"; fi
  return "$2"
}
