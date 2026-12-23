"""A local stand-in for the iPhone subprocess, with no external dependencies."""
import json
import sys
import time
from pathlib import Path


def emit(**item):
    print(json.dumps(item, ensure_ascii=False), flush=True)


assert sys.dont_write_bytecode
if sys.argv[1] == "devices":
    usb = dict(id="phone", platform="iPhone", transport="USB", state="device", model="iPhone17,2 · iOS 27.3")
    wifi = Path(__file__).with_name("apple-wifi").exists()
    items = [usb]
    if wifi:
        items += [dict(usb, id="wifi:phone", transport="Wi-Fi"), dict(usb, id="wifi:other", transport="Wi-Fi")]
        Path(__file__).with_name("apple-args").write_text(" ".join(sys.argv[2:]))
    emit(devices=[item for item in items if item["id"] not in sys.argv[2:]], usbComplete=True, wifiComplete=wifi)
elif sys.argv[1] == "apps":
    print(json.dumps([{"id": "com.example.my-game", "name": "A&B 游戏"}]))
else:
    assert "--frame-batches" in sys.argv
    emit(status="准备镜像")
    time.sleep(0.12)
    emit(elapsed=0, sampledAt=1700000000, cpu=15, gameFPS=60, gameIntervalsNS=[20833333] * 100, gameSegment=1, deviceWatts=2.3)
    emit(elapsed=1, sampledAt=1700000001, cpu=16, gameFPSStatus="等待游戏呈现帧", gameSegment=1, gameIntervalsNS=[])
    for line in sys.stdin:
        number = int(line.split()[1])
        emit(resetID=number-1)
        emit(elapsed=10, cpu=95, deviceWatts=6.8)
        emit(resetID=number)
        emit(elapsed=0, sampledAt=1700000020, cpu=17, gameSegment=2)
