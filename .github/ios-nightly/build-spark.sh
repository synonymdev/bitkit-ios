#!/usr/bin/env bash
set -euo pipefail
fixture="$PWD/.cache/local-backend/infra/spark-regtest"
out="$RUNNER_TEMP/spark-bin"
mkdir -p "$out"
cd "$RUNNER_TEMP"
fetch() {
  git init -q "$1"
  git -C "$1" fetch -q --depth 1 "https://github.com/$2.git" "$3"
  git -C "$1" checkout -q --detach FETCH_HEAD
  test "$(git -C "$1" rev-parse HEAD)" = "$3"
}
export CARGO_BUILD_JOBS=2 CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_OPT_LEVEL=1
export CARGO_PROFILE_RELEASE_STRIP=debuginfo CARGO_PROFILE_RELEASE_DEBUG=0
export CARGO_TARGET_DIR="$RUNNER_TEMP/spark-target"
export CARGO_NET_GIT_FETCH_WITH_CLI=true
export GOMAXPROCS=3
export LIBCLANG_PATH
LIBCLANG_PATH="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib"
build() {
  local args=() name
  for name in "$@"; do args+=(-p "$name"); done
  cargo +stable build --release --locked "${args[@]}"
  for name in "$@"; do install -m 755 "$CARGO_TARGET_DIR/release/$name" "$out"; done
  rm -rf "$CARGO_TARGET_DIR"
  df -h .
}
curl -fsSL --retry 4 https://bitcoincore.org/bin/bitcoin-core-31.0/bitcoin-31.0-arm64-apple-darwin.tar.gz -o bitcoin.tgz
echo 'a2d7a13b4da53d4a3e4c517f3a0269e2429813417bb320d3b268993cfdc545d0  bitcoin.tgz' | shasum -a 256 -c -
tar xzf bitcoin.tgz bitcoin-31.0/bin/{bitcoind,bitcoin-cli}
install -m 755 bitcoin-31.0/bin/{bitcoind,bitcoin-cli} "$out"
curl -fsSL --retry 4 https://release.ariga.io/atlas/atlas-darwin-arm64-v0.36.0 -o "$out/atlas"
echo "98fee6838472a9d2f90f91453449dae9a5acfdc12c36afefae67625fbf3f10fd  $out/atlas" | shasum -a 256 -c -
chmod +x "$out/atlas"

fetch operator-src breez/spark b54845c68118197124c53eff5d0fa2db4338e3b5
git -C operator-src apply "$fixture"/operator-{status-filter,adaptor-v2}.patch
sed -i '' 's/fmt.Sprintf(":%d", args.HttpPort)/fmt.Sprintf("127.0.0.1:%d", args.HttpPort)/' operator-src/spark/bin/operator/main.go
cp -R operator-src/spark/so/ent/migrate/migrations "$out/"
(cd operator-src/spark && go build -o "$out/operator" ./bin/operator)
fetch sync-src breez/data-sync adaa7b1df8bd37a9a34efe09373ff7fa81c4668e
(cd sync-src && go build -o "$out/data-sync" .)
go clean -cache -modcache
(cd operator-src/signer && build spark-frost-signer)
fetch ldk-src JssDWt/ldk-server 856f82c17da0dbb52657254deecb8045ca573fa2
git -C ldk-src apply "$fixture/ldk-server-ssp.patch"
(cd ldk-src && build ldk-server ldk-server-cli)
fetch sdk-src breez/spark-sdk 7b61242274e068861d66dc6de7527671e2926cf0
git -C sdk-src apply "$fixture/sspd-silent-payment-proof.patch"
cp sdk-src/regtest/local/nix/operator.sh sdk-src/crates/spark-itest/docker/so.config.yaml "$out/"
cp sdk-src/regtest/local/scripts/{miner,lib}.sh "$out/"
sed -i '' 's|github.com/breez/boltz-client|github.com/coincubetech/boltz-client|g' sdk-src/Cargo.{toml,lock}
(cd sdk-src && build sspd ssp-cli lnurl)
fetch index-src mempool/electrs 141215c349d5cfbabf8f2b925f3dcea59fed0510
cd index-src
cargo +stable build --release --locked --bin electrs
install -m 755 "$CARGO_TARGET_DIR/release/electrs" "$out"
rm -rf "$CARGO_TARGET_DIR"
