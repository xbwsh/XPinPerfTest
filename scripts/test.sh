#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p .build/module-cache
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/.build/ios}"
export MACOSX_DEPLOYMENT_TARGET=13.0
cargo test --manifest-path ios/Cargo.toml --locked
xcrun swiftc -swift-version 5 -enable-bare-slash-regex -target "$(uname -m)-apple-macosx13.0" \
  -module-cache-path "$PWD/.build/module-cache" scripts/Release.swift Tests/ReleaseRegression.swift -o "$work/release"
"$work/release" "$work"
install -m 755 Tests/Fixtures/adb "$work/adb"
for fixture in bridge hdc; do
  xcrun swiftc -swift-version 5 -module-cache-path "$PWD/.build/module-cache" \
    "Tests/Fixtures/$fixture.swift" -o "$work/$fixture"
done
source ../XPinCore/link.sh
xcrun swiftc "${core_flags[@]}" -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
  -module-cache-path "$PWD/.build/module-cache" -strict-concurrency=complete \
  Sources/XPinPerfTest/{ADB,AppSettings,ChartScale,ChartTimeLabel,DeviceCenter,RecordingStore,RecordingTimeline,Export,FPSLayer,HDC,HarmonySampler,IOSBridge,MetricSeries,Monitor,Sampler,Subprocess,Updater,UpdateTransaction,WirelessHistory,WirelessADBServer}.swift \
  Tests/{Regression,HarmonyRegression,ExportRegression}.swift -o "$work/check"
"$work/check" "$work"
