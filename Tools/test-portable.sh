#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Current manifest contract is Foundation-only; one source is compiled by both app and tests.
swiftc -swift-version 5 -module-cache-path "$tmp/cache" \
  Source/FolderGrowth.swift Source/TrashReview.swift Source/Maintenance.swift Source/UpdateManifest.swift Tools/PortableTests.swift -o "$tmp/test"
"$tmp/test"
python3 Tools/verify-contract.py
