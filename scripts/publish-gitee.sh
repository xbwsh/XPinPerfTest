#!/bin/bash
set -euo pipefail
base=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -enable-bare-slash-regex -target "$(uname -m)-apple-macosx13.0" -module-cache-path "$base/.build/module-cache" \
    "$base/scripts/Release.swift" "$base/scripts/Gitee.swift" -o "$work/publish"
"$work/publish" "$@"
