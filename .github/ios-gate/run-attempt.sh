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
stop_server() {
  [[ -n "${server:-}" ]] || return 0
  kill "$server" 2>/dev/null || true
  for _ in {1..50}; do
    kill -0 "$server" 2>/dev/null || break
    sleep 0.1
  done
  kill -KILL "$server" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
  server=
}
trap stop_server EXIT

start_server() {
  local started=$SECONDS
  ./node_modules/.bin/appium --address 127.0.0.1 --port "$APPIUM_PORT" \
    --use-drivers=xcuitest --log-level info --log-no-colors >"$dir/appium.log" 2>&1 &
  server=$!
  while kill -0 "$server" 2>/dev/null && (( SECONDS - started < 120 )); do
    if curl -fs --max-time 3 "http://127.0.0.1:$APPIUM_PORT/status" |
      jq -e '.value.ready == true' >/dev/null; then
      echo "Appium ready in $((SECONDS - started))s; recording: $RECORD_VIDEO"
      return 0
    fi
    sleep 1
  done
  if kill -0 "$server" 2>/dev/null; then
    echo "::warning::Appium startup timed out after $((SECONDS - started))s"
    sample "$server" 2 -file "$dir/startup-$1.sample" >/dev/null 2>&1 || true
  else
    echo "::warning::Appium exited during startup"
  fi
  stop_server
  mv "$dir/appium.log" "$dir/startup-$1.log"
  return 1
}

for startup in 1 2; do
  if start_server "$startup"; then
    ./ci_run_ios.sh --mochaOpts.grep "$1"
    exit 0
  fi
done
echo "::error::Appium unavailable after two launches; see $dir/startup-*"
exit 1
