#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/config.sh"
test "$SPARK_LOCAL_CONFIG_B64" = "$EXPECTED_CONFIG"
bin="$RUNNER_TEMP/spark-bin"
PATH="$bin:$(brew --prefix postgresql@16)/bin:$PATH"
: "${scripts:?}"
export POSTGRES_HOST=127.0.0.1 POSTGRES_PORT=25432 POSTGRES_USER=postgres POSTGRES_PASSWORD=postgres
export BITCOIND_RPC_PORT=18443 BITCOIND_ZMQ_PORT=28332 BLOCK_INTERVAL_SECONDS=0
export DKG_MIN_AVAILABLE_KEYS=12000 DKG_BATCH_SIZE=2000 SO_CONFIG="$bin/so.config.yaml"
export SSP_GRPC_URI=http://127.0.0.1:59050 LEAVES_PER_DENOMINATION=8 MAX_DENOMINATION_POWER=16
export LNURL_URL=http://127.0.0.1:23083 DATA_SYNC_WEB_URL=http://127.0.0.1:23082
export OPERATOR_URLS="http://127.0.0.1:23535 http://127.0.0.1:23536 http://127.0.0.1:23537"
export SPARK_CONFIG_PATH="$LOCAL_DIR/spark-config.json" MEMPOOL_PORT=23090 SSP_PORT=23049 LNURL_PORT=23083 DATA_SYNC_PORT=23081
git apply "$here/native.patch"
git apply --whitespace=error "$here/spark-payment.patch"
git apply --whitespace=error "$here/spark-home.patch"
git apply --whitespace=error "$here/spark-send.patch"
git apply --whitespace=error "$here/spark-savings.patch"
for name in scripts LOCAL_DIR BITCOIND_RPC_URL BITCOIND_RPC_USER BITCOIND_RPC_PASSWORD SPARK_LOCAL_CHAIN_URL; do
  echo "$name=${!name}" >> "$GITHUB_ENV"
done
echo "$bin" >> "$GITHUB_PATH"
cd "$SPARK_LOCAL_DIR"
mkdir bitcoin logs tmp sync
start() {
  local service=$1
  shift
  "$@" </dev/null >"logs/$service.log" 2>&1 &
  echo "$! $service" >> services
}
start bitcoin bitcoind -regtest -datadir="$PWD/bitcoin" -server -txindex -fallbackfee=0.00000253 \
  -bind=127.0.0.1 -rpcport=18443 -rpcuser="$BITCOIND_RPC_USER" -rpcpassword="$BITCOIND_RPC_PASSWORD" \
  -zmqpubrawblock=tcp://127.0.0.1:28332 -printtoconsole
bitcoin-cli -regtest -rpcuser="$BITCOIND_RPC_USER" -rpcpassword="$BITCOIND_RPC_PASSWORD" \
  -rpcwait -rpcwaittimeout=60 getblockcount
start miner "$bin/miner.sh"
start electrs electrs --network=regtest --daemon-rpc-addr=127.0.0.1:18443 \
  --cookie="$BITCOIND_RPC_USER:$BITCOIND_RPC_PASSWORD" --jsonrpc-import --db-dir="$PWD/index" \
  --http-addr=127.0.0.1:3002 --electrum-rpc-addr=127.0.0.1:60001
start nginx nginx -e stderr -p "$PWD" -c "$here/nginx.conf"
start sync env GRPC_LISTEN_ADDRESS=127.0.0.1:23081 GRPC_WEB_LISTEN_ADDRESS=127.0.0.1:23082 \
  SQLITE_DIR_PATH="$PWD/sync" data-sync
start alice ldk-server "$LOCAL_DIR/ldk-alice.toml"
start lightning ldk-server "$LOCAL_DIR/ldk-ssp.toml"
start channel env SSP_NODE_ADDRESS=127.0.0.1:9735 SSP_BASE_URL=127.0.0.1:3536 \
  SSP_TLS_CERT="$LDK_SSP_SEED_DIR/tls.crt" "$scripts/lightning.sh"
initdb -D postgres -U postgres --auth=trust >/dev/null
pg_ctl -D postgres -l logs/postgres.log -o "-h 127.0.0.1 -p 25432 -c max_connections=300" -w start
for db in sparkoperator_0 sparkoperator_1 sparkoperator_2 sspd lnurl; do
  createdb -h 127.0.0.1 -U postgres -p 25432 "$db"
done
for i in 0 1 2; do
  atlas migrate apply --dir "file://$bin/migrations" \
    --url "postgres://postgres:postgres@127.0.0.1:25432/sparkoperator_$i?sslmode=disable" >"logs/migrate-$i.log"
  start "operator-$i" env SPARK_OPERATOR_INDEX="$i" OPERATOR_PORT="$((18535+i))" \
    SPARK_OPERATOR_KEY="$(printf "0$((i+1))%.0s" {1..32})" sh "$bin/operator.sh"
done
for i in 0 1 2; do
  until SPARK_OPERATOR_INDEX=$i OPERATOR_ADDRESS="127.0.0.1:$((18535+i))" "$scripts/operator-ready.sh"; do
    while read -r pid service; do
      [[ $service == channel ]] || kill -0 "$pid" || { echo "::error::$service exited"; exit 1; }
    done < services
    sleep 5
  done
  echo "Operator $i ready"
done
start sspd env SSPD_DB_URL=postgres://postgres:postgres@127.0.0.1:25432/sspd \
  SSPD_BITCOIND_RPC_PASSWORD="$BITCOIND_RPC_PASSWORD" SSPD_WALLET_SEED="$SSP_WALLET_SEED" \
  SSPD_LDK_SERVER_API_KEY="$LDK_SERVER_API_KEY" SSPD_LDK_SERVER_INVOICE_SIGNING_KEY="$LDK_SERVER_NODE_SECRET_KEY" \
  sspd --config="$LOCAL_DIR/sspd.toml" --address=127.0.0.1:23049 --internal-address=127.0.0.1:59050 \
  --network=regtest --auto-migrate --chain-poll-interval-seconds=1 --bitcoind-rpc-address="$BITCOIND_RPC_URL" \
  --bitcoind-rpc-user="$BITCOIND_RPC_USER" --leaves-per-denomination=8 --max-denomination-power=16 \
  --ldk-server-url=127.0.0.1:3536 --ldk-server-cert-path="$LDK_SSP_SEED_DIR/tls.crt"
start lnurl env BREEZ_LNURL_NETWORK=regtest BREEZ_LNURL_SPARK_CONFIG="$LOCAL_DIR/spark-config-internal.json" \
  BREEZ_LNURL_DB_URL=postgres://postgres:postgres@127.0.0.1:25432/lnurl BREEZ_LNURL_AUTO_MIGRATE=true \
  lnurl --scheme=http --address=127.0.0.1:23083 --domains=127.0.0.1:23083,localhost:23083 \
  --ssp-auth-seed="$LNURL_AUTH_SEED" --max-registrations-per-day=0
start funder "$scripts/funder.sh"
"$scripts/ready.sh"
curl -fsS --max-time 5 "$SPARK_LOCAL_CHAIN_URL/v1/fees/recommended" |
  jq -e '[.fastestFee, .halfHourFee, .hourFee, .economyFee, .minimumFee] | all(. == 1)'
