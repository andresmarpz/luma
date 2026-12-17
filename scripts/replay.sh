#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
sources=()
for file in engine/*.swift; do
    [[ "$file" == "engine/Bridge.swift" ]] && continue
    sources+=("$file")
done
swiftc -swift-version 5 -target arm64-apple-macos15.0 -O "${sources[@]}" scripts/replay/main.swift -o .build/replay
LUMA_RESOURCES=engine .build/replay "$@"
