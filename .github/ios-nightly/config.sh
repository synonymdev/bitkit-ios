#!/usr/bin/env bash
set -euo pipefail
export SPARK_LOCAL_DIR="$RUNNER_TEMP/spark"
export LOCAL_DIR="$SPARK_LOCAL_DIR/local"
PATH="$(brew --prefix openssl@3)/bin:$PATH"
export scripts="$PWD/.cache/local-backend/infra/spark-regtest/scripts"
set -a
source "$scripts/../spark.env"
set +a
export OPERATOR_ADDRESSES="localhost:18535 localhost:18536 localhost:18537"
export OPERATOR_PUBLIC_PORTS="23535 23536 23537"
export SSP_PUBLIC_PORT=23049 PUBLIC_HOST=127.0.0.1
export LDK_SSP_SEED_DIR="$SPARK_LOCAL_DIR/ldk" LDK_ALICE_SEED_DIR="$SPARK_LOCAL_DIR/alice"
export LDK_BITCOIND_RPC_ADDRESS=127.0.0.1:18443
export BITCOIND_RPC_URL=http://127.0.0.1:18443
export SPARK_LOCAL_CHAIN_URL=http://127.0.0.1:23090/api
export CHAIN_API_URL=$SPARK_LOCAL_CHAIN_URL
"$scripts/init.sh"
sed -i '' 's/0\.0\.0\.0:/127.0.0.1:/g' "$LOCAL_DIR"/ldk-*.toml
export SPARK_LOCAL_CONFIG_B64
SPARK_LOCAL_CONFIG_B64=$(base64 < "$LOCAL_DIR/spark-config.json" | tr -d '\n')
