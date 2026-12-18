#!/usr/bin/env bash
# Runs the smoke executables that verify.py --link leaves, on the oldest iOS and tvOS simulators of this Mac.
# With OLD_IOS (a version or build, e.g. 15.5), first tries to download that runtime from Apple.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
smoke="${1:-$root/quiche-bindgen/target/apple/smoke}"
arch="$(uname -m)"
if [[ -n "${OLD_IOS:-}" ]]; then
    xcodebuild -downloadPlatform iOS -buildVersion "$OLD_IOS" || echo "iOS $OLD_IOS is not available for this Xcode: using the installed ones"
fi
for platform in iOS tvOS; do
    lower="$(tr '[:upper:]' '[:lower:]' <<<"$platform")"
    # Oldest runtime of the platform, and a device type it supports.
    read -r runtime version device < <(xcrun simctl list runtimes -j | python3 -c '
import json, sys
found = [r for r in json.load(sys.stdin)["runtimes"]
         if r.get("isAvailable") and r.get("platform", r["name"].split()[0]) == sys.argv[1] and r.get("supportedDeviceTypes")]
if not found: sys.exit("no simulator runtime for " + sys.argv[1])
r = min(found, key=lambda r: [int(x) for x in r["version"].split(".")])
print(r["identifier"], r["version"], r["supportedDeviceTypes"][0]["identifier"])' "$platform")
    executable="$(ls "$smoke/$arch-apple-$lower"*-simulator | head -1)"
    id="$(xcrun simctl create "quiche-smoke-$lower" "$device" "$runtime")"
    trap 'xcrun simctl delete "$id" || true' EXIT
    xcrun simctl bootstatus "$id" -b >/dev/null
    echo "Running $(basename "$executable") on $platform $version ($arch simulator)"
    xcrun simctl spawn "$id" "$executable"
    xcrun simctl shutdown "$id"
    xcrun simctl delete "$id"
    trap - EXIT
done
