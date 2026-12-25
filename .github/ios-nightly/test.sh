#!/usr/bin/env bash
set -eo pipefail
gate=.ci/.github/ios-gate
unset CI
case "$SUITE" in
  spark) export BITKIT_LOCAL_SPARK=1 ;;
  usdt) export BITKIT_LOCAL_USDT=1 ;;
  *) exit 2 ;;
esac
mkdir -p artifacts
(
  while true; do
    date -u
    sysctl vm.swapusage kern.memorystatus_vm_pressure_level || true
    vm_stat
    ps -axo pid,pcpu,rss,comm | sort -k2,2nr | head -15 || true
    sleep 60
  done
) >artifacts/host-resources.log 2>&1 &
sampler=$!
trap 'kill "$sampler" 2>/dev/null || true' EXIT
logs=()
for attempt in 1 2 3; do
  filter=$(node "$gate/shards.mjs" grep "$SUITE" "${logs[@]}")
  log="$RUNNER_TEMP/$SUITE-$attempt.log"
  logs+=("$log")
  echo "$SUITE attempt $attempt: $filter"
  if [[ "$attempt" == 2 ]]; then
    command -v ffmpeg >/dev/null || brew install ffmpeg
    ffmpeg -hide_banner -encoders | grep -w libx264
  fi
  if ATTEMPT="$attempt" bash "$gate/run-attempt.sh" "$filter" \
    --spec "./test/specs/$SUITE.e2e.ts" 2>&1 | tee "$log"; then
    node "$gate/shards.mjs" check "$SUITE" "${logs[@]}" | tee "artifacts/$SUITE.json"
    exit 0
  fi
  if ! grep -q '🧪 Start:' "$log"; then
    echo "::error::No tests started"
    exit 1
  fi
done
exit 1
