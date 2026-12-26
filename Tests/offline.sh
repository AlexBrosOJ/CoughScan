#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for model in CoughScan/*.mlmodel; do
    xcrun coremlcompiler compile "$model" "$tmp"
done
cp CoughScan/*.bin "$tmp/"
xcrun swiftc -O -module-cache-path "$tmp/cache" -parse-as-library CoughScan/Models.swift \
    CoughScan/UploadQueuePolicy.swift CoughScan/Local*.swift Tests/OfflineChecks.swift -o "$tmp/test"
"$tmp/test" "$tmp" < "${1:-/dev/null}"
