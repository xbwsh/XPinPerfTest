#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -f ../XPinCore/build-output.sh || ! -f ../XPinCore/Sources/XPinCore/DebugHostLauncher.swift ||
      ! -f ../XPinCore/Sources/XPinCore/HarmonyClient.swift || ! -f ../XPinCore/Sources/XPinCore/HarmonyBattery.swift ||
      ! -f ../XPinCore/Sources/XPinCore/SharedADBHost.swift || ! -f ../XPinCore/Sources/XPinCore/PerformanceReport.swift ||
      ! -f ../XPinCore/Sources/XPinCore/Thermal/ThermalSession.swift ]]; then
    echo "请同步更新同级 XPinCore 源码，须包含 PerformanceReport 原生报表、共享 ADB、鸿蒙和热像模块。" >&2
    exit 1
fi

case "${1:-}" in
    --dev|--sync-dev|--local-dev) channel=development ;;
    "") channel=release ;;
    *) echo "用法：$0 [--dev|--sync-dev|--local-dev]" >&2; exit 1 ;;
esac
if [[ "$channel" == release ]]; then
    bash ../XPinCore/check-release.sh "$PWD"
fi
source ../XPinCore/build-output.sh
revision=$(xpin_source_revision)
./scripts/build-app-catalog.sh
xpin_prepare_dist
work=$(mktemp -d "$PWD/dist/.xpin-build.XXXXXXXX")
dest="dist/XPinPerfTest.app"
cleanup_build() {
    if [ -d "$work/previous.app" ] && [ ! -e "$dest" ]; then
        mv "$work/previous.app" "$dest" || {
            echo "旧版保留在 $work/previous.app" >&2
            return 1
        }
    fi
    rm -rf "$work"
}
trap cleanup_build EXIT
app="$work/XPinPerfTest.app"
mkdir -p "$app/Contents/Helpers"
mkdir -p .build/module-cache "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 644 .build/catalog.zip "$app/Contents/Resources/catalog.zip"
install -m 644 android/XPinHardware.sh "$app/Contents/Resources/XPinHardware.sh"
./scripts/build-ios.sh "$app"
install -m 644 Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
install -m 644 Resources/SidebarIcon.png "$app/Contents/Resources/SidebarIcon.png"
install -m 644 Resources/AppIcon-Dark.png "$app/Contents/Resources/AppIcon-Dark.png"
install -m 644 LICENSE "$app/Contents/Resources/LICENSE.txt"

# Bundle adb so the app works on Macs without Android Platform Tools installed.
adb_src="${XPIN_ADB_SRC:-}"
if [ -z "$adb_src" ]; then
    for candidate in \
        "${ANDROID_HOME:-}/platform-tools/adb" \
        "${ANDROID_SDK_ROOT:-}/platform-tools/adb" \
        "$HOME/Library/Android/sdk/platform-tools/adb" \
        "$(command -v adb || true)"; do
        if [ -n "$candidate" ] && [ -x "$candidate" ]; then adb_src="$candidate"; break; fi
    done
fi
if [ -z "$adb_src" ] || [ ! -x "$adb_src" ]; then
    echo "找不到 adb；请安装 Android Platform Tools，或用 XPIN_ADB_SRC 指定 adb 路径" >&2
    exit 1
fi
install -m 755 "$adb_src" "$app/Contents/Resources/adb"
adb_notice="$(dirname "$adb_src")/NOTICE.txt"
if [ -f "$adb_notice" ]; then
    install -m 644 "$adb_notice" "$app/Contents/Resources/adb-NOTICE.txt"
fi
./scripts/build-hdc.sh "$app/Contents/Resources"
xcrun swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx13.0" \
    -module-name XPinPerfTestUpdate -module-cache-path "$PWD/.build/module-cache" \
    Sources/XPinPerfTest/UpdateTransaction.swift Sources/XPinPerfTestUpdate/main.swift -o "$app/Contents/Helpers/XPinPerfTestUpdate"
codesign --force --sign - "$app/Contents/Helpers/XPinPerfTestUpdate"
source ../XPinCore/link.sh
xcrun swiftc "${core_flags[@]}" -O -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
    -module-name XPinPerfTest -module-cache-path "$PWD/.build/module-cache" \
    Sources/XPinPerfTest/*.swift -o .build/XPinPerfTest
install -m 755 .build/XPinPerfTest "$app/Contents/MacOS/XPinPerfTest"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.xpinperftest.monitor</string>
    <key>CFBundleName</key><string>XPin PerfTest</string>
    <key>CFBundleDisplayName</key><string>XPin PerfTest</string>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 xbwsh · GNU GPL v3.0</string>
    <key>CFBundleExecutable</key><string>XPinPerfTest</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>XPinBrandColor</key><string>blue</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.0.16</string>
    <key>CFBundleVersion</key><string>16</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key>
    <string>仅在启用热像预览或同步录制时读取 InfiRay C200 Pro，用于保存测试期间的热像与各测温框的表面温度。</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>XPin PerfTest 需要访问本地网络，通过 Wi-Fi 发现并连接手机，并通过 Bonjour 检测其他 XPin 应用的采集状态。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_adb._tcp</string>
        <string>_adb-tls-connect._tcp</string>
        <string>_adb-tls-pairing._tcp</string>
        <string>_xpin-cap._udp</string>
        <string>_apple-mobdev2._tcp</string>
    </array>
</dict>
</plist>
PLIST
/usr/bin/plutil -insert XPinBuildChannel -string "$channel" "$app/Contents/Info.plist"
/usr/bin/plutil -insert XPinSourceRevision -string "$revision" "$app/Contents/Info.plist"
./scripts/check-ios.sh "$app"
bash ../XPinCore/version-resource.sh "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
# Build an independently testable app without replacing an installed app or release.
if [[ "${1:-}" == --local-dev ]]; then
    mkdir -p "$PWD/.build/Local.noindex"
    xcrun swift "$core_dir/install-dev.swift" "$app" "$PWD/.build/Local.noindex"
    exit 0
fi
# Install from staging, leaving the release bundle and symbols intact.
if [[ "${1:-}" == --sync-dev ]]; then
    xcrun swift "$core_dir/install-dev.swift" "$app"
    exit 0
fi
if [ -d "$dest" ]; then mv "$dest" "$work/previous.app"; fi
mv "$app" "$dest"
xpin_check_registration "${dest##*/}" "$work/registry" \
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ "$channel" == development ]]; then
    xcrun swift "$core_dir/install-dev.swift" "$dest"
fi
printf '%s\n' "$PWD/$dest"
