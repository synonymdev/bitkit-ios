#!/usr/bin/env bash
set -euo pipefail

# Only the Node Bridge layer from the E2E suite's pinned trezor-user-env ARM64 image.
digest=366ed488aeca586ca2a1c01c0dd1ba752466bba8b1e1d1614370234dcb98190f
repo=trezor/trezor-user-env
token=$(curl -fsSL --retry 3 "https://ghcr.io/token?service=ghcr.io&scope=repository:$repo:pull" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')
curl -fsSL --retry 3 -H "Authorization: Bearer $token" \
  "https://ghcr.io/v2/$repo/blobs/sha256:$digest" -o bridge.tgz
echo "$digest  bridge.tgz" | shasum -a 256 -c -
tar -xzf bridge.tgz -C native --strip-components=4 \
  trezor-user-env/src/binaries/node-bridge/{bin.js,ui/index.html}
