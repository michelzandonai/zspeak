#!/bin/bash
set -euo pipefail
# Mede somente busca de corte e limite do preview; não executa ASR ou microfone.
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$TASK_ROOT/scripts/benchmarks/workspace.sh"
create_benchmark_workspace preview
xcrun swiftc -O -whole-module-optimization -swift-version 6 \
  "$TASK_ROOT/zspeak/SpeechSampleTrimmer.swift" \
  "$TASK_ROOT/zspeak/SpeechSignalConditioner.swift" \
  "$TASK_ROOT/zspeak/AudioSamplePadding.swift" \
  "$TASK_ROOT/zspeak/LiveTranscription.swift" \
  "$TASK_ROOT/scripts/benchmarks/LivePreviewBacklogBenchmark.swift" \
  -o "$TASK_TEMP/preview-benchmark"
"$TASK_TEMP/preview-benchmark"
