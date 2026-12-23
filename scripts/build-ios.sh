#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:?Expected app directory}"
command -v cargo >/dev/null || { echo "构建 iPhone 原生组件需要 Rust 和 Cargo" >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=13.0
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/.build/ios}"
target=$(rustc -vV | awk '/^host: /{print $2}')
mkdir -p "$app/Contents/Helpers" "$app/Contents/Resources" .build/module-cache
cargo build --manifest-path ios/Cargo.toml --release --locked
helper="$app/Contents/Helpers/XPinPerfTestIOS"
install -m 755 "$CARGO_TARGET_DIR/release/xpin-ios" "$helper"
cargo metadata --manifest-path ios/Cargo.toml --format-version 1 --filter-platform "$target" --offline --locked |
    xcrun swift -module-cache-path "$PWD/.build/module-cache" scripts/ios-notices.swift > "$app/Contents/Resources/iOS-NOTICE.txt"
codesign --force --sign - "$helper"
./scripts/check-ios.sh "$app"
