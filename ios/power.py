"""Battery-side power readings."""

import asyncio
import math
from dataclasses import dataclass, field

from pymobiledevice3.services.diagnostics import DiagnosticsService


def numeric(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def battery_sample(info):
    if info is None:
        return {"powerStatus": "设备未返回电池数据"}

    current = info.instant_amperage
    if isinstance(current, int) and 2**63 <= current < 2**64:
        current -= 2**64
    voltage = info.voltage
    flow = voltage * current / 1_000_000 if numeric(current) and numeric(voltage) and voltage > 0 else None

    if info.is_charging is True or (flow is not None and flow > 0):
        detail = "充电中 · 电池净放电" if flow is not None and flow < 0 else "充电中 · 电池净输入"
        return {"powerStatus": detail, "batteryFlowWatts": flow}
    if info.external_connected is True:
        return {"powerStatus": "外接供电 · 电池净功率", "batteryFlowWatts": flow}
    if info.external_connected is not False:
        return {"powerStatus": "外接供电状态未知"}
    if flow is None or flow > 0:
        return {"powerStatus": "设备未返回有效电池电流"}
    return {"powerStatus": "电池放电 · 整机估算", "deviceWatts": abs(flow)}


@dataclass
class PowerReadings:
    battery: dict = field(default_factory=dict)
    battery_time: float = float("-inf")

    def sample(self, now, since=float("-inf")):
        if self.battery_time >= since and now - self.battery_time <= 6:
            return dict(self.battery)
        return {}


async def track_battery(phone, readings):
    loop = asyncio.get_running_loop()
    while True:
        try:
            async with DiagnosticsService(phone) as service:
                while True:
                    started = loop.time()
                    info = await asyncio.wait_for(service.get_battery_info(), timeout=5)
                    readings.battery = battery_sample(info)
                    readings.battery_time = started
                    await asyncio.sleep(2)
        except Exception:
            if asyncio.current_task() is not None and asyncio.current_task().cancelling():
                raise asyncio.CancelledError()
            readings.battery = {"powerStatus": "电池诊断暂不可用"}
            readings.battery_time = loop.time()
            await asyncio.sleep(4)
