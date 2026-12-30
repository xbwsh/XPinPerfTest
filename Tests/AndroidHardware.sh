#!/bin/bash
# Exercise the actual device script on an isolated procfs/sysfs fixture.
set -euo pipefail
work="$1/hardware"
mkdir -p "$work"
sed -e "s|/proc/|$work/proc/|g" -e "s|/sys/|$work/sys/|g" android/XPinHardware.sh > "$work/probe"
fixture() {
    mkdir -p "$work/${1%/*}"
    printf '%s\n' "$2" > "$work/$1"
}
probe() {
    /bin/sh -c 'xpin_pkg=org.example.app; pidof(){ [ "$1" = "$xpin_pkg" ] && printf "%s\n" "$PIDS"; }; . "$1"' sh "$work/probe"
}
export PIDS=42
fixture proc/stat $'cpu  105 0 15 500 0\ncpu0 33 0 8 250 0\ncpu3 72 0 7 250 0\nintr 999999'
fixture proc/42/stat '42 (test a) b) S 1 2 3 4 5 6 7 8 9 10 120 24 0 0 1 0 10 0 17319 0 42'
fixture proc/42/status $'Name:\tTest\nVmRSS:\t524288 kB\nThreads: 10'
fixture sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 1400000
fixture sys/devices/system/cpu/cpu3/cpufreq/cpuinfo_cur_freq 2300000
fixture sys/class/kgsl/kgsl-3d0/gpu_busy_percentage '47 %'
fixture sys/class/kgsl/kgsl-3d0/gpuclk 450000000
fixture sys/class/thermal/thermal_zone3/type gpu-thermal
fixture sys/class/thermal/thermal_zone3/temp 42100
fixture sys/class/thermal/thermal_zone4/type battery
fixture sys/class/thermal/thermal_zone4/temp 99900
fixture sys/class/devfreq/123.gpu/cur_freq 380000000
fixture sys/class/devfreq/123.gpu/load '65% @ 380000000'
probe > "$work/actual"
cat > "$work/expected" <<'EXPECTED'
cpu 105 0 15 500 0
XPIN_CORE=0 33 0 8 250 0
XPIN_CORE=3 72 0 7 250 0
XPIN_PROC=42 17319 120 24
XPIN_RSS_KB=524288
XPIN_KHZ=0 1400000
XPIN_KHZ=3 2300000
XPIN_GPU_HZ=450000000
XPIN_GPU_PERCENT=47 %
XPIN_GPU_MC=42100
EXPECTED
diff -u "$work/expected" "$work/actual"
mv "$work/sys/class/kgsl" "$work/disabled"
PIDS="42 54" probe > "$work/alternate"
if grep -Eq 'XPIN_PROC|XPIN_RSS_KB' "$work/alternate"; then exit 1; fi
grep -Fxq 'XPIN_GPU_HZ=380000000' "$work/alternate"
grep -Fxq 'XPIN_GPU_PERCENT=65' "$work/alternate"
mv "$work/proc" "$work/denied-proc"
mv "$work/sys" "$work/denied-sys"
[[ -z "$(probe)" ]]
echo 'PASS Android probe with sparse cores, process-name punctuation, ambiguous PID, KGSL/devfreq, GPU zones and denied nodes'
