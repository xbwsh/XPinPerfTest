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
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p .build/module-cache
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/.build/ios}"
export MACOSX_DEPLOYMENT_TARGET=13.0
jdk="${JAVA_HOME:-$(/usr/libexec/java_home -v 17)}"
"$jdk/bin/javac" -d "$work" android/XPinRing.java android/XPinCommand.java Tests/XPinRingTest.java
"$jdk/bin/java" -cp "$work" XPinRingTest
bash Tests/AndroidHardware.sh "$work"
cargo test --manifest-path ios/Cargo.toml --locked
xcrun swiftc -swift-version 5 -enable-bare-slash-regex -target "$(uname -m)-apple-macosx13.0" \
  -module-cache-path "$PWD/.build/module-cache" scripts/Release.swift Tests/ReleaseRegression.swift -o "$work/release"
"$work/release" "$work"
install -m 755 Tests/Fixtures/adb "$work/adb"
install -m 644 android/XPinHardware.sh "$work/XPinHardware.sh"
for fixture in bridge hdc; do
  xcrun swiftc -swift-version 5 -module-cache-path "$PWD/.build/module-cache" \
    "Tests/Fixtures/$fixture.swift" -o "$work/$fixture"
done
source ../XPinCore/link.sh
source scripts/test-sources.sh
xcrun swiftc "${core_flags[@]}" -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
  -module-cache-path "$PWD/.build/module-cache" -strict-concurrency=complete \
  "${sources[@]}" \
  Tests/{Regression,WirelessReconnectRegression,SharedADBRegression,HarmonyRegression,RedmiRegression,ExportRegression,DeliveryRegression,FrameVerificationRegression,MeasurementRegression}.swift -o "$work/check"
python3 Tests/Fixtures/shared_adb.py "$work/check"
if [[ -n "${XPIN_TEST_ADB:-}" ]]; then
    python3 -B Tests/Fixtures/isolated_adbd.py "$XPIN_TEST_ADB" "$work/check"
fi
"$work/check" "$work"
