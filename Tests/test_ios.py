import asyncio
import random
import struct
import sys
import unittest
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios"))
import xpin_ios as bridge
from game_fps import (FrameTrace, GameFPS, KdHeaderV2, KdThreadmap, PRESENTED_FRAME,
                      RAW_VERSION2_BYTES, V2_EVENTS_ALIGNMENT)
from power import PowerReadings, battery_sample


class FrameTests(unittest.TestCase):
    def test_trace_only_counts_frames_from_the_selected_process(self):
        frames = GameFPS(True, frame_batches=True)
        trace = FrameTrace(frames)
        header = (RAW_VERSION2_BYTES + KdHeaderV2(2, 0, 0, 1, 24_000_000).build()
                  + KdThreadmap(17, 7, "game").build() + KdThreadmap(28, 8, "other").build())
        trace.feed(None, header.ljust(V2_EVENTS_ALIGNMENT, b"\0"), 10)

        def event(tid, seconds):
            return struct.pack("<QQQdQQIIQ", 0, 0, 0, seconds, 0, tid, PRESENTED_FRAME, 0, 0)

        self.assertIn("打开所选应用", frames.sample(10)["gameFPSStatus"])
        frames.select_process(7)
        trace.feed(None, event(28, 99) + event(999, 99.5), 10)
        self.assertEqual(frames.sample(10)["gameIntervalsNS"], [])
        # The target presents at 60 fps. Interleaved events from another app
        # would double the result if the process filter were ever removed.
        events = b"".join(event(17 if i % 2 == 0 else 28, 100 + i / 120) for i in range(241))
        trace.feed(None, events[:101], 12)
        trace.feed(None, events[101:], 12)
        sample = frames.sample(12)
        self.assertAlmostEqual(sample["gameFPS"], 60)
        self.assertEqual(sample["gameIntervalsNS"], [16_666_667] * 120)
        frames.select_process(8)
        trace.feed(None, event(17, 103), 13)
        self.assertEqual(frames.sample(13)["gameIntervalsNS"], [])

    def test_device_clock_splits_frames_delivered_in_a_burst(self):
        frames = GameFPS(True, frame_batches=True)
        frames.select_process(7)
        # Two seconds of frames arrived ahead of the first CPU sample.
        for i in range(121):
            frames.add_frame(7, 100 + i / 120, 200.0)
        for i in range(1, 61):
            frames.add_frame(7, 101 + i / 60, 200.0)
        first = frames.sample(200, device_time=101)
        self.assertAlmostEqual(first["gameFPS"], 120)
        self.assertEqual(first["gameIntervalsNS"], [8_333_333] * 120)
        second = frames.sample(200.036, device_time=102)
        self.assertAlmostEqual(second["gameFPS"], 60)
        self.assertEqual(second["gameIntervalsNS"], [16_666_667] * 60)
        # No trace for the next second. Never repeat the last valid reading.
        empty = frames.sample(201, device_time=103)
        self.assertNotIn("gameFPS", empty)
        self.assertEqual(empty["gameIntervalsNS"], [])

    def test_queued_frames_respect_resets_and_missing_clock(self):
        frames = GameFPS(True, frame_batches=True)
        frames.select_process(7)
        for i in range(121):
            frames.add_frame(7, 101 + i / 120, 50)
        self.assertNotIn("gameFPS", frames.sample(50, device_time=100))
        frames.select_process(8)
        self.assertEqual(frames.sample(51, device_time=102)["gameIntervalsNS"], [])
        for i in range(121):
            frames.add_frame(8, 102 + i / 120, 52)
        frames.clear()
        self.assertEqual(frames.sample(52)["gameIntervalsNS"], [])
        for i in range(61):
            frames.add_frame(8, 103 + i / 60, 53)
        fallback = frames.sample(53, device_time=None)
        self.assertAlmostEqual(fallback["gameFPS"], 60)
        self.assertEqual(len(fallback["gameIntervalsNS"]), 60)

    def test_incompatible_clock_does_not_block_the_trace(self):
        frames = GameFPS(True, frame_batches=True)
        frames.select_process(7)
        for i in range(61):
            frames.add_frame(7, 30000 + i / 60, 1)
        sample = frames.sample(1, device_time=1)
        self.assertAlmostEqual(sample["gameFPS"], 60)
        self.assertEqual(len(sample["gameIntervalsNS"]), 60)
        self.assertNotIn("gameFPS", frames.sample(2, device_time=2))

    def test_stale_fps_is_not_replayed(self):
        frames = GameFPS(True)
        frames.select_process(23)
        for i in range(121):
            t = 1 + i / 60
            frames.add_frame(23, t, t)
        self.assertAlmostEqual(frames.sample(3)["gameFPS"], 60)
        for now in (4, 5, 6, 6.1):
            sample = frames.sample(now)
            self.assertNotIn("gameFPS", sample)
            self.assertAlmostEqual(sample["gameLowFPS"], 60)
        frames.select_process(42)
        self.assertNotIn("gameLowFPS", frames.sample(7))

    def test_editable_intervals_are_delivered_exactly_once(self):
        frames = GameFPS(True, frame_batches=True)
        frames.select_process(7)
        for i in range(121):
            frames.add_frame(7, 1 + i / 60, 1 + i / 60)
        first = frames.sample(3)
        self.assertEqual(first["gameIntervalsNS"], [16_666_667] * 120)
        self.assertAlmostEqual(first["gameFPS"], 60)
        self.assertNotIn("gameLowFPS", first)
        self.assertEqual(frames.sample(4)["gameIntervalsNS"], [])
        self.assertEqual(frames.slow, [])
        self.assertEqual(frames.remaining, [])
        frames.add_frame(7, 3.5, 3.5)
        frames.select_process(8)
        self.assertEqual(frames.sample(5)["gameIntervalsNS"], [])
        frames.add_frame(8, 10, 10)
        frames.add_frame(8, 20, 20)
        self.assertEqual(frames.sample(20)["gameIntervalsNS"], [])

    def test_incremental_low_matches_full_sort(self):
        rng = random.Random(28)
        frames = GameFPS(True)
        frames.select_process(1)
        previous = 7
        intervals = []
        frames.add_frame(1, previous, previous)
        for count in range(1, 5002):
            now = previous + rng.uniform(0.0081, 0.0085)
            intervals.append(now - previous)
            frames.add_frame(1, now, now)
            previous = now
            if count == 99:
                self.assertNotIn("gameLowFPS", frames.sample(now))
            elif count >= 100 and count % 100 in (0, 1):
                n = (count + 99) // 100
                expected = n / sum(sorted(intervals, reverse=True)[:n])
                self.assertAlmostEqual(frames.sample(now)["gameLowFPS"], expected)

    def test_charge_and_stale_power(self):
        info = SimpleNamespace(instant_amperage=2**64 - 1000, voltage=4000,
                               is_charging=False, external_connected=False)
        self.assertEqual(battery_sample(info)["deviceWatts"], 4)
        info.external_connected = True
        self.assertNotIn("deviceWatts", battery_sample(info))
        cache = PowerReadings({"deviceWatts": 6.8}, 2)
        self.assertEqual(cache.sample(5, since=3), {})
        self.assertEqual(cache.sample(5, since=1), {"deviceWatts": 6.8})


class BridgeTests(unittest.IsolatedAsyncioTestCase):
    async def test_installed_apps_start_the_same_trace_on_supported_ios(self):
        for bundle, version, supported in (("com.miHoYo.hkrpg", "27.3", True),
                                           ("com.tencent.smoba", "27.3", True),
                                           ("org.example.another", "27.3.1", True),
                                           ("com.tencent.smoba", "27.2", False)):
            app = {"Path": "/game.app", "CFBundleExecutable": "game"}
            service = SimpleNamespace(get_apps=AsyncMock(return_value={bundle: app}))
            phone = SimpleNamespace(product_version=version)
            dvt = object()

            async def stream(tap, control, info, selected, path, name, frames, power):
                self.assertEqual((selected, path, name), (bundle, app["Path"], app["CFBundleExecutable"]))
                # Give the background tasks a turn before sample() cancels them.
                await asyncio.sleep(0)
                if supported:
                    trace.assert_awaited_once_with(dvt, frames)
                else:
                    trace.assert_not_called()
                    self.assertIn("iOS 版本", frames.sample(0)["gameFPSStatus"])

            with (self.subTest(bundle=bundle, version=version),
                  patch.object(bridge, "trusted_device", return_value=nullcontext(phone)),
                  patch.object(bridge, "InstallationProxyService", return_value=nullcontext(service)),
                  patch.object(bridge, "developer_provider", return_value=nullcontext()),
                  patch.object(bridge, "DvtProvider", return_value=nullcontext(dvt)),
                  patch.object(bridge, "ProcessControl", return_value=nullcontext()),
                  patch.object(bridge, "DeviceInfo", return_value=nullcontext()),
                  patch.object(bridge.Sysmontap, "create", AsyncMock(return_value=nullcontext())),
                  patch.object(bridge, "track_battery", AsyncMock()),
                  patch.object(bridge, "track_game_fps", AsyncMock()) as trace,
                  patch.object(bridge, "stream_metrics", stream),
                  patch.object(sys, "stdin", None)):
                await bridge.sample("wifi:test", bundle, frame_batches=True)

    async def test_stream_uses_absolute_mach_time_for_batched_trace(self):
        frames = GameFPS(True, frame_batches=True)
        frames.select_process(7)

        async def rows(_):
            now = asyncio.get_running_loop().time()
            for i in range(241):
                frames.add_frame(7, 100 + i / 120, now)
            yield [{"pid": 7}], 101000, 38
            yield [{"pid": 7}], 102000, 42
            yield [{"pid": 7}], 103000, 33

        data = []
        info = SimpleNamespace(mach_time_info=AsyncMock(return_value={"numer": 1000000, "denom": 1}))
        with (patch.object(bridge, "iter_timed_samples", rows),
              patch.object(bridge, "find_pid", AsyncMock(return_value=7)),
              patch.object(bridge, "emit", data.append)):
            with self.assertRaises(StopAsyncIteration):
                await bridge.stream_metrics(None, None, info, "app", None, None, frames, PowerReadings())
        self.assertEqual([item["elapsed"] for item in data], [0, 1, 2])
        self.assertEqual([item["cpu"] for item in data], [38, 42, 33])
        self.assertEqual([item.get("gameFPS") for item in data], [120, 120, None])
        self.assertEqual([len(item["gameIntervalsNS"]) for item in data], [120, 120, 0])

    async def test_wireless_timeout_preserves_usb(self):
        attached = {"id": "phone", "state": "device", "transport": "USB"}
        with (patch.object(bridge, "list_devices", AsyncMock(return_value=[object()])),
              patch.object(bridge, "describe_device", AsyncMock(return_value=attached)),
              patch.object(bridge, "wifi_devices", AsyncMock(side_effect=TimeoutError)),
              patch.object(bridge, "emit") as emit):
            await bridge.devices()
            self.assertEqual(emit.call_args.args[0], {"devices": [attached], "usbComplete": True,
                                                     "wifiComplete": False})

    async def test_usb_error_preserves_wireless(self):
        wifi = {"id": "wifi:phone", "state": "device", "transport": "Wi-Fi"}
        with (patch.object(bridge, "list_devices", AsyncMock(side_effect=OSError)),
              patch.object(bridge, "wifi_devices", AsyncMock(return_value=([wifi], True))),
              patch.object(bridge, "emit") as emit):
            await bridge.devices()
            self.assertEqual(emit.call_args.args[0], {"devices": [wifi], "usbComplete": False,
                                                     "wifiComplete": True})

    async def test_multiple_wifi_devices_survive_one_failed_probe(self):
        async def probe(host, *_):
            if host == "slow":
                raise TimeoutError()
            return SimpleNamespace(udid=host, paired=True, close=AsyncMock(),
                                   all_values={"ProductType": "iPhone17,2"})

        groups = [["first"], ["slow"], ["second"]]
        with (patch.object(bridge, "wifi_pair_records", AsyncMock(return_value=[{}])),
              patch.object(bridge, "wifi_host_lists", AsyncMock(return_value=groups)),
              patch.object(bridge, "connect_wifi_host", probe)):
            found, complete = await bridge.wifi_devices()
        self.assertFalse(complete)
        self.assertEqual({item["id"] for item in found}, {"wifi:first", "wifi:second"})

    async def test_disconnected_iphone_is_skipped_before_usbmux_and_bonjour(self):
        usb = SimpleNamespace(serial="one", is_network=False)
        wifi = SimpleNamespace(serial="one", is_network=True)
        attached = {"id": "one", "state": "device", "transport": "USB"}
        with (patch.object(bridge, "list_devices", AsyncMock(return_value=[usb, wifi])),
              patch.object(bridge, "describe_device", AsyncMock(return_value=attached)) as describe,
              patch.object(bridge, "wifi_pair_records", AsyncMock(return_value=[{"device": "one"}])),
              patch.object(bridge, "wifi_host_lists", AsyncMock()) as browse,
              patch.object(bridge, "get_mobdev2_lockdowns") as fallback,
              patch.object(bridge, "emit") as emit):
            await bridge.devices(excluded=["wifi:one"])
            describe.assert_awaited_once_with(usb)
            browse.assert_not_awaited()
            fallback.assert_not_called()
            self.assertEqual(emit.call_args.args[0]["devices"], [attached])

    async def test_other_iphone_remains_discoverable_after_disconnect(self):
        one, two = {"device": "one"}, {"device": "two"}
        phone = SimpleNamespace(udid="two", all_values={"ProductType": "iPhone17,2"}, paired=True, close=AsyncMock())
        with (patch.object(bridge, "wifi_pair_records", AsyncMock(side_effect=[[one, two], [one]])),
              patch.object(bridge, "wifi_host_lists", AsyncMock(return_value=[["host2"]])),
              patch.object(bridge, "connect_wifi_host", AsyncMock(return_value=phone)) as connect):
            found, complete = await bridge.wifi_devices(excluded={"wifi:one"})
            self.assertTrue(complete)
            self.assertEqual([item["id"] for item in found], ["wifi:two"])
            connect.assert_awaited_once_with("host2", [two], bridge.WIFI_SCAN_CONNECT_TIMEOUT)
            phone.close.assert_awaited_once()

    async def test_partial_usb_scan_is_not_a_disconnect(self):
        attached = {"id": "phone", "state": "device", "transport": "USB"}
        usb = SimpleNamespace(is_network=False)
        with (patch.object(bridge, "list_devices", AsyncMock(return_value=[usb, usb])),
              patch.object(bridge, "describe_device", AsyncMock(side_effect=[attached, TimeoutError()])),
              patch.object(bridge, "wifi_devices", AsyncMock(return_value=([], True))),
              patch.object(bridge, "emit") as emit):
            await bridge.devices()
        self.assertEqual(emit.call_args.args[0], {"devices": [attached], "usbComplete": False,
                                                 "wifiComplete": True})

    async def test_reset_ignores_previous_interval_and_cached_battery(self):
        async def rows(_):
            yield [{"pid": 1}], 1000, 95
            yield [{"pid": 1}], 2000, 20
            yield [{"pid": 1}], 3000, 30

        data = []
        frames = GameFPS(True)
        frames.select_process(1)
        for i in range(121):
            frames.add_frame(1, 1 + i/60, asyncio.get_running_loop().time())
        power = PowerReadings({"deviceWatts": 6.8}, asyncio.get_running_loop().time() - 3)
        info = SimpleNamespace(mach_time_info=AsyncMock(return_value={"numer": 1000000, "denom": 1}))
        with (patch.object(bridge, "_RESET_REQUESTED", 8),
              patch.object(bridge, "iter_timed_samples", rows),
              patch.object(bridge, "find_pid", AsyncMock(return_value=1)),
              patch.object(bridge, "emit", data.append)):
            with self.assertRaises(StopAsyncIteration):
                await bridge.stream_metrics(None, None, info, "app", None, None, frames, power)
        self.assertEqual(data[0], {"resetID": 8})
        self.assertEqual([item["cpu"] for item in data[1:]], [20, 30])
        self.assertEqual([item["elapsed"] for item in data[1:]], [0, 1])
        for item in data[1:]:
            self.assertNotIn("deviceWatts", item)
            self.assertNotIn("gameLowFPS", item)
            self.assertGreater(item["sampledAt"], 0)
