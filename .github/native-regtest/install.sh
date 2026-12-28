#!/usr/bin/env bash
set -euo pipefail

bin="$RUNNER_TEMP/regtest/bin"
mkdir -p "$bin"
cd "$RUNNER_TEMP/regtest"

fetch() {
  curl -fsSL --retry 4 --max-time 180 "$1" -o "$2"
  echo "$3  $2" | shasum -a 256 -c -
}

fetch https://bitcoincore.org/bin/bitcoin-core-26.0/bitcoin-26.0-arm64-apple-darwin.tar.gz \
  bitcoin.tar.gz c25af199a4006f23528985492ea33437574b3203c11ad1aa3bd1b8d33c6f6576
tar -xzf bitcoin.tar.gz bitcoin-26.0/bin/bitcoind bitcoin-26.0/bin/bitcoin-cli
install -m 755 bitcoin-26.0/bin/{bitcoind,bitcoin-cli} "$bin"
echo "$bin" >> "$GITHUB_PATH"
if [[ ${1:-full} == chain ]]; then exit 0; fi

fetch https://github.com/lightningnetwork/lnd/releases/download/v0.18.0-beta/lnd-darwin-arm64-v0.18.0-beta.tar.gz \
  lnd.tar.gz 5b42f9a5eeebcdb640c4a58331bddcc8d2f3921662f70c577700dda42b4f9749
tar -xzf lnd.tar.gz
install -m 755 lnd-darwin-arm64-v0.18.0-beta/{lnd,lncli} "$bin"
