#!/bin/bash
set -euo pipefail
base=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 -enable-bare-slash-regex -target "$(uname -m)-apple-macosx13.0" -module-cache-path "$base/.build/module-cache" \
    "$base/scripts/Release.swift" "$base/scripts/Gitee.swift" -o "$work/publish"
"$work/publish" "$@"

# The publisher has verified the final attachment list. Offline checks never install.
sync_dev=false
for arg in "$@"; do
    case "$arg" in
        --check) exit 0 ;;
        --attach) sync_dev=true ;;
    esac
done
if [[ "$sync_dev" == true ]]; then
    unset GITEE_TOKEN GH_TOKEN GITHUB_TOKEN
    if ! "$base/scripts/build-app.sh" --sync-dev; then
        echo "Gitee 发布已完成，但本地开发版同步失败。请单独运行 ./scripts/build-app.sh --sync-dev 重试。" >&2
        exit 1
    fi
fi
