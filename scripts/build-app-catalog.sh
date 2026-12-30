#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
platform="${XPIN_ANDROID_PLATFORM:-android-35}"
tools="${XPIN_ANDROID_BUILD_TOOLS:-35.0.0}"
jdk="${JAVA_HOME:-$(/usr/libexec/java_home -v 17)}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p .build
"$jdk/bin/javac" --release 8 -classpath "$sdk/platforms/$platform/android.jar" \
    -d "$work" android/XPinAppCatalog.java android/XPinRecorder.java android/XPinRing.java android/XPinCommand.java
JAVA_HOME="$jdk" "$sdk/build-tools/$tools/d8" --min-api 26 \
    --lib "$sdk/platforms/$platform/android.jar" --output "$work/catalog.zip" "$work"/*.class
/usr/bin/zip -q -j "$work/catalog.zip" android/XPinHardware.sh
install -m 644 "$work/catalog.zip" .build/catalog.zip
