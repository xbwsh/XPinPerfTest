#!/bin/bash
set -euo pipefail
app="${1:?Expected app directory}"
helper="$app/Contents/Helpers/XPinPerfTestIOS"
test -x "$helper" && test ! -L "$helper" || { echo "缺少内置 iPhone 原生组件" >&2; exit 1; }
test -s "$app/Contents/Resources/iOS-NOTICE.txt"
if [[ -n "$(find "$app/Contents" \( -iname '*.py' -o -iname '*.pyc' -o -iname 'libpython*' -o -iname 'python*' -o -name iOSRuntime \) -print -quit)" ]]; then
    echo "应用内含旧版解释器或脚本，已停止打包" >&2
    exit 1
fi
lipo "$helper" -verify_arch "$(uname -m)"
codesign --verify --strict "$helper"
if ! otool -L "$helper" | awk 'NR>1 && $1 !~ /^\/(usr\/lib|System\/Library)\// {exit 1}'; then
    echo "iPhone 原生组件依赖外部动态库" >&2; exit 1
fi
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
result=$(env -i HOME="$home" PATH=/usr/bin:/bin "$helper" check)
version=$(printf '%s\n' "$result" | plutil -extract version raw -o - -)
expected=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
if [[ -z "$version" || "$version" != "$expected" ]]; then
    echo "iPhone 组件版本 $version 与主程序 $expected 不一致，已停止构建" >&2
    exit 1
fi
echo "iPhone native • $version"
