#!/bin/bash
# Offline test of the one Update button's order of steps (Sources/revive-display/UpdatesFlow.swift): the Mac app first,
# then the iMac, the note kept across the app's relaunch, the failure paths, a missing iMac, an iMac that is current.
# No iMac, no network, no installed app, nothing outside this repo: UpdatesFlow.swift is compiled with a fake "host"
# (OneUpdate/main.swift) and the output is checked line by line. Exit status 1 if one check fails.
#   software/revive-display/tests/test-one-update.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
tmp="$root/_tmp/one-update-test"
rm -rf "$tmp"; mkdir -p "$tmp"
trap 'rm -rf "$tmp"; rmdir "$root/_tmp" 2>/dev/null || true' EXIT
swiftc -O -module-cache-path "$tmp/modules" -o "$tmp/one-update-test" \
  "$here/../Sources/revive-display/UpdatesFlow.swift" "$here/OneUpdate/main.swift"
"$tmp/one-update-test"
