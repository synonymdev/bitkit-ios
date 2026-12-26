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
restarts=0
recipientRetries=0
peerReconnects=0
for attempt in 1 2 3; do
  filter=$(node "$gate/shards.mjs" grep "$SUITE" "${logs[@]}")
  for marker in artifacts/spark_*-submitted; do
    [[ -f "$marker" ]] || continue
    scenario=${marker##*/}
    scenario=${scenario%-submitted}
    if [[ "$filter" == *"$scenario"* ]]; then
      echo "::error::$scenario already submitted a Lightning payment; refusing to repeat it"
      exit 1
    fi
  done
  if [[ -f artifacts/usdt-confirm-started && "$filter" == *usdt_2* ]]; then
    echo "::error::USDT confirmation started; refusing to repeat payment"
    exit 1
  fi
  log="$RUNNER_TEMP/$SUITE-$attempt.log"
  logs+=("$log")
  echo "$SUITE attempt $attempt: $filter"
  if [[ "$attempt" == 2 ]]; then
    command -v ffmpeg >/dev/null || brew install ffmpeg
    ffmpeg -hide_banner -encoders | grep -w libx264
  fi
  while true; do
    status=0
    ATTEMPT="$attempt" bash "$gate/run-attempt.sh" "$filter" \
      --spec "./test/specs/$SUITE.e2e.ts" 2>&1 | tee "$log" || status=$?
    if [[ "$SUITE" == spark && "$status" != 0 ]]; then
      python3 .ci/.github/ios-nightly/spark-diagnostics.py "$RUNNER_TEMP/spark/logs" \
        >> "artifacts/attempt-$attempt/spark-services.log" || echo "::warning::Spark diagnostics unavailable"
      if [[ -f "$RUNNER_TEMP/spark/logs/operator-http.log" ]]; then
        tail -1000 "$RUNNER_TEMP/spark/logs/operator-http.log" > "artifacts/attempt-$attempt/operator-http.log"
      fi
    fi
    if (( status == 0 || restarts > 0 )) || grep -q '🧪 Start:' "$log" ||
      ! grep -q 'Failed to create a session' "$log" ||
      ! grep -Eq 'aborted due to timeout.*4723/session' "$log"; then
      break
    fi
    restarts=1
    echo "::warning::[infrastructure-retry] $SUITE session timed out before any test started; restarting Appium once"
    mv "artifacts/attempt-$attempt" artifacts/session-timeout
    xcrun simctl bootstatus "$SIMULATOR_UDID" -b
  done
  recipientRetries=$((recipientRetries + $(awk '/\[navigation-retry\] UsdtRecipientContinue/ {n++} END {print n+0}' "$log")))
  peerReconnects=$((peerReconnects + $(awk '/\[infrastructure-retry\] reconnecting Alice/ {n++} END {print n+0}' "$log")))
  if (( status == 0 )); then
    node "$gate/shards.mjs" check "$SUITE" "${logs[@]}" |
      jq -c --argjson count "$recipientRetries" --argjson restarts "$restarts" --argjson peers "$peerReconnects" \
        '. + {sessionRestarts: $restarts, recipientNavigationRetries: $count, peerReconnects: $peers}' |
      tee "artifacts/$SUITE.json"
    exit 0
  fi
  if ! grep -q '🧪 Start:' "$log"; then
    echo "::error::No tests started"
    exit 1
  fi
done
exit 1
