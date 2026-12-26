#!/usr/bin/env bash
set -euo pipefail
umask 077
root=$RUNNER_TEMP/usdt
infra=$PWD/.cache/usdt-infra
if [[ $1 == build ]]; then
  ./scripts/usdt-fixture prepare
  ./scripts/usdt-fixture env | sed 's/^export //' >> "$GITHUB_ENV"
  mkdir "$root"
  cp -R "$infra/usdt/." "$root"
  test "$(git -C service rev-parse HEAD)" = "$(jq -r .service "$root/pins.json")"
  node -e '
    const config = require("js-yaml").load(require("fs").readFileSync(process.argv[1], "utf8"))
    const env = config.services["usdt-gateway"].environment
    for (const [k,v] of Object.entries(env)) console.log(`${k}=${v}`)
  ' "$infra/docker-compose.yml" > "$root/gateway.env"
  (cd service && npm ci --ignore-scripts --no-audit && npm run build)
  cd "$root"
  npm ci --ignore-scripts --no-audit
  sed -i '' 's/host: "0.0.0.0"/host: "127.0.0.1"/' node_modules/@pimlico/alto/esm/rpc/server.js
  npm test
  version=$(jq -er .anvil pins.json)
  curl -fsSL --retry 4 "https://github.com/foundry-rs/foundry/releases/download/v$version/foundry_v${version}_darwin_arm64.tar.gz" -o foundry.tgz
  echo '56049728e25e44a61c7f2e49438023b0890cb45850ffcb7c882f90cd998baf83  foundry.tgz' | shasum -a 256 -c -
  tar xzf foundry.tgz anvil
  sed -i '' -e "s|'/run/secrets/usdt_upstream'|process.env.UPSTREAM_FILE|" \
    -e "s|'0.0.0.0'|'127.0.0.1'|g" server.cjs
  exit 0
fi

service=$PWD/service
trace="$PWD/.ci/.github/ios-nightly/usdt-http.cjs"
mkdir -p artifacts
export USDT_HTTP_TRACE="$PWD/artifacts/usdt-http.log"
cd "$root"
[[ $ARBITRUM_RPC_URL == https://* && $ARBITRUM_RPC_URL != *$'\n'* && $ARBITRUM_RPC_URL != *$'\r'* ]]
export UPSTREAM_FILE="$root/upstream"
trap 'rm -f "$UPSTREAM_FILE"' EXIT
printf 'ARBITRUM_RPC_URL=%s\n' "$ARBITRUM_RPC_URL" > "$UPSTREAM_FILE"
unset ARBITRUM_RPC_URL
node --require "$trace" server.cjs >server.log 2>&1 </dev/null &
server=$!
node wait.cjs upstream
rm -f "$UPSTREAM_FILE"
./anvil --host 127.0.0.1 --port 23450 --fork-url http://127.0.0.1:23455 \
  --fork-block-number "$(jq -er .forkBlock pins.json)" --chain-id 42161 --hardfork prague \
  --silent --block-time 1 --compute-units-per-second 150 --fork-retry-backoff 1000 \
  --no-fork-node-info >anvil.log 2>&1 </dev/null &
anvil=$!
until node cli.cjs status >/dev/null 2>&1; do
  kill -0 "$server" "$anvil"
  sleep 2
done
echo 'Arbitrum fork and fixture ready'
key=$(node -p "require('viem').toHex(require('./contracts.cjs').executor.getHdKey().privateKey)")
node --require "$trace" node_modules/@pimlico/alto/esm/cli/alto.js \
  --entrypoints 0x4337084D9E255Ff0702461CF8895CE9E3b5Ff108 --rpc-url http://127.0.0.1:23450 \
  --executor-private-keys "$key" --utility-private-key "$key" --port 23451 --chain-type default \
  --safe-mode false --enable-debug-endpoints true --min-executor-balance 0 --log-level warn \
  --json true >alto.log 2>&1 </dev/null &
alto=$!
until node -e "require('./rpc.cjs').rpc('http://127.0.0.1:23451','eth_supportedEntryPoints').catch(()=>process.exit(1))"; do
  kill -0 "$alto"
  sleep 1
done
echo 'Bundler ready'
cd "$service"
HOST=127.0.0.1 node --require "$trace" --env-file="$root/gateway.env" dist/index.js >"$root/gateway.log" 2>&1 </dev/null &
gateway=$!
until curl -fs --max-time 3 http://127.0.0.1:23453/healthz >/dev/null; do
  kill -0 "$gateway"
  sleep 1
done
echo 'Gateway ready'
