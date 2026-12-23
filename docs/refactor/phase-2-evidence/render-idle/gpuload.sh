#!/bin/zsh
# GPU+CPU load: loop Metal-heavy test classes until killed
source /private/tmp/claude-501/s/992969116150/scratchpad/env.sh
while true; do ST --skip-build --filter 'TerminalRenderIntegrationUXContinuityBenchmarks|TerminalRenderingAndMetalTests|TerminalMetalRendererTests' > /dev/null 2>&1; done
