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
pidfile="$RUNNER_TEMP/gate-appium.pid"
load_pidfile="$RUNNER_TEMP/gate-simulator-load.pid"
ready() {
  curl -fs --max-time 3 "http://127.0.0.1:$APPIUM_PORT/status" |
    jq -e '.value.ready == true' >/dev/null
}

stop_server() {
  [[ -n "${server:-}" ]] || return 0
  kill "$server" 2>/dev/null || true
  for _ in {1..50}; do
    kill -0 "$server" 2>/dev/null || break
    sleep 0.1
  done
  kill -KILL "$server" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
  rm -f "$pidfile"
  server=
}
finish() {
  stop_server
  if [[ -s "$dir/appium.log" ]]; then
    if grep -Eq '<-- POST /session [45][0-9]{2} ' "$dir/appium.log"; then
      echo "::warning::[infrastructure] Appium session creation failed at least once; see attempt $ATTEMPT"
    fi
    python3 .ci/.github/ios-gate/latency.py "$dir/appium.log" > "$dir/latency.json" ||
      echo "::warning::Could not summarize Appium latency"
  fi
}
if [[ "$1" == --prepare || "$1" == --stop ]]; then
  trap stop_server EXIT
else
  trap finish EXIT
fi

start_server() {
  local started=$SECONDS
  ./node_modules/.bin/appium --address 127.0.0.1 --port "$APPIUM_PORT" \
    --use-drivers=xcuitest --log-level info --log-no-colors --log-timestamp </dev/null >"$dir/appium.log" 2>&1 &
  server=$!
  while kill -0 "$server" 2>/dev/null && (( SECONDS - started < 120 )); do
    if ready; then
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

if [[ "$1" == --prepare ]]; then
  python3 .ci/.github/ios-gate/simulator-load.py </dev/null > artifacts/simulator-load.log 2>&1 &
  echo $! > "$load_pidfile"
  if start_server prepare; then
    echo "$server" > "$pidfile"
    trap - EXIT
  fi
  exit 0
fi

if [[ "$1" == --stop && -s "$load_pidfile" ]]; then
  pid=$(cat "$load_pidfile")
  if [[ "$pid" =~ ^[0-9]+$ ]] && ps -ww -p "$pid" -o command= | grep -q 'ios-gate/simulator-load.py'; then
    kill "$pid" 2>/dev/null || true
  fi
  rm -f "$load_pidfile"
fi

if [[ -f "$pidfile" ]]; then
  pid=$(cat "$pidfile")
  if [[ "$pid" =~ ^[0-9]+$ ]] && ps -ww -p "$pid" -o command= | grep -q 'appium.*--use-drivers=xcuitest'; then
    server=$pid
    if [[ "$1" == --stop ]]; then exit 0; fi
    if ready; then
      echo "Reusing prepared Appium; recording: $RECORD_VIDEO"
      ./ci_run_ios.sh --mochaOpts.grep "$@"
      exit 0
    fi
    stop_server
  fi
  rm -f "$pidfile"
fi
if [[ "$1" == --stop ]]; then exit 0; fi

for startup in 1 2; do
  if start_server "$startup"; then
    ./ci_run_ios.sh --mochaOpts.grep "$@"
    exit 0
  fi
done
echo "::error::Appium unavailable after two launches; see $dir/startup-*"
exit 1
