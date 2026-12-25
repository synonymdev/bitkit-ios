#!/usr/bin/env bash
set -euo pipefail

dir="artifacts/attempt-$ATTEMPT"
mkdir -p "$dir"
export RECORD_VIDEO=false
if [[ "$ATTEMPT" != 1 ]]; then
  export RECORD_VIDEO=true
fi
export KEEP_RETRY_VIDEO="$RECORD_VIDEO"

export EXTERNAL_APPIUM=true
export APPIUM_PORT=4723
./node_modules/.bin/appium --address 127.0.0.1 --port "$APPIUM_PORT" \
  --log-level info --log-no-colors >"$dir/appium.log" 2>&1 &
server=$!
cleanup() {
  kill "$server" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
}
trap cleanup EXIT

deadline=$((SECONDS + 120))
until curl -fs --max-time 3 "http://127.0.0.1:$APPIUM_PORT/status" |
  jq -e '.value.ready == true' >/dev/null; do
  if ! kill -0 "$server" 2>/dev/null || (( SECONDS >= deadline )); then
    echo "::error::Appium not ready; see $dir/appium.log"
    exit 1
  fi
  sleep 1
done
echo "Appium ready in ${SECONDS}s; recording: $RECORD_VIDEO"
./ci_run_ios.sh --mochaOpts.grep "$1"
