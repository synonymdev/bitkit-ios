#!/usr/bin/env bash
# Copy a local Paykit v0.2 build into LocalPackages/Paykit.
# Usage: scripts/fetch-paykit.sh [paykit-rs checkout]   (default: $PAYKIT_RS, or ../paykit-rs)
# In the paykit-rs checkout, build it first with paykit-ffi/build_ios.sh.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
paykit="${1:-${PAYKIT_RS:-$repo_root/../paykit-rs}}"
dist="$paykit/paykit-ffi/dist/ios"
target="$repo_root/LocalPackages/Paykit"
[[ -d "$dist/PaykitFFI.xcframework" && -d "$dist/Sources/Paykit" ]] || {
    echo "error: no iOS build at $dist; run paykit-ffi/build_ios.sh there" >&2
    exit 1
}
rm -rf "$target/PaykitFFI.xcframework" "$target/Sources"
mkdir -p "$target/Sources"
cp -R "$dist/PaykitFFI.xcframework" "$target/"
cp -R "$dist/Sources/Paykit" "$target/Sources/"
echo "Copied Paykit from $dist"
