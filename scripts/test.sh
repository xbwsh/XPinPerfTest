#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p .build/module-cache
cp Tests/Fixtures/{adb,hdc,bridge.py} "$work/"
chmod +x "$work/adb" "$work/hdc"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
  -module-cache-path "$PWD/.build/module-cache" -strict-concurrency=complete \
  Sources/XPinPerfTest/{ADB,AppSettings,ChartScale,ChartTimeLabel,DeviceCenter,RecordingTimeline,Export,FPSLayer,HDC,HarmonySampler,IOSBridge,MetricSeries,Monitor,Sampler,Subprocess,Updater,UpdateTransaction,WirelessADBServer}.swift \
  Tests/{Regression,HarmonyRegression}.swift -o "$work/check"
"$work/check" "$work" "$(command -v python3)"
python3 -B Tests/check_export.py "$work/report.xlsx" "$work/edited.xlsx" "$work/harmony.xlsx"
support="${XPIN_IOS_HOME:-$HOME/Library/Application Support/XPinPerfTest}"
python="${XPIN_IOS_PYTHON:-$support/ios-venv/bin/python}"
if [ ! -x "$python" ]; then
    python=$(command -v python3)
fi
"$python" -B -m unittest discover -s Tests -p 'test_*.py' -v
