#!/bin/zsh
# usage: repro.sh <label> <N>
source /private/tmp/claude-501/s/992969116150/scratchpad/env.sh
label=$1; N=${2:-20}
out=/private/tmp/claude-501/s/992969116150/scratchpad/$label; mkdir -p $out
gl=(); for i in 1 2 3 4; do /private/tmp/claude-501/s/992969116150/scratchpad/gpuload.sh & gl+=$!; done
pids=()
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do yes > /dev/null & pids+=$!; done
echo "load pids: $pids" > $out/load.txt
for t in TerminalRenderIntegrationDiagnosticsAndAccessibilityTests/testDiagnosticsModeSeparationPrivacyAndVisibleDebugHUDScreenshot MacTerminalSurfaceHostTests/testIdleStaticAndHiddenPaneProduceZeroGPUSubmissions; do
  name=${t##*/}; pass=0; fail=0
  for n in $(seq 1 $N); do
    uptime >> $out/$name.uptime
    if ST --skip-build --filter "SwiftTermTests.$t" > $out/$name.$n.log 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); grep -E "error:|XCTAssert" $out/$name.$n.log | head -3 >> $out/$name.failures; fi
  done
  echo "$name pass=$pass fail=$fail" >> $out/summary.txt
done
kill $pids $gl; wait 2>/dev/null; pkill -f gpuload.sh; sleep 2; pkill -f "filter TerminalRenderIntegrationUXContinuityBenchmarks"
echo done >> $out/summary.txt
