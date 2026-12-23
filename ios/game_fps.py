"""Measure the selected process's presented frames on a supported iOS trace format."""

import asyncio
import heapq
import math
import logging
import struct
from collections import deque

from pykdebugparser.kd_buf_parser import KdHeaderV2, KdThreadmap, RAW_VERSION2_BYTES, V2_EVENTS_ALIGNMENT
from pykdebugparser.kevent import KD_BUF_SIZE, from_kd_bufs
from pykdebugparser.trace_handlers.trace import (
    TRACE_DATA_EXEC,
    TRACE_DATA_NEWTHREAD,
    TRACE_DATA_THREAD_TERMINATE_PID,
    TRACE_LOST_EVENTS,
)
from pymobiledevice3.services.dvt.instruments.core_profile_session_tap import CoreProfileSessionTap, STACKSHOT_HEADER

# On the verified build, this callback's count matched Apple's Presented Frame Stats
# in every interval, including an interval with skipped frames. Its third argument
# contains the actual presentation time as a double, in seconds on the device clock.
PRESENTED_FRAME = 0x31CA0145
TRACE_FILTERS = {0x31CA0000, 0x07000000, 0x07020000}
FRAME_TIMEOUT_SECONDS = 3.0
SAMPLE_TIMEOUT_SECONDS = 12.0
LOW_MINIMUM_FRAMES = 100


class GameFPS:
    def __init__(self, available, frame_batches=False):
        self.available = available
        # The desktop timeline owns the editable cumulative statistic. Keep
        # the standalone command compatible without retaining two full heaps.
        self.pending_ns = [] if frame_batches else None
        self.pid = None
        self.pending_frames = deque()
        self.times = deque()
        self.slow = []
        self.remaining = []
        self.slow_sum = 0.0
        self.segment = 0
        self.last_received = None
        self.error = False

    def select_process(self, pid):
        if pid != self.pid:
            self.pid = pid
            self.clear()

    def add_frame(self, pid, present_time, received):
        if self.pid is None or pid != self.pid or not math.isfinite(present_time) or present_time <= 0:
            return
        if self.pending_frames and present_time <= self.pending_frames[-1][0]:
            return
        if self.times and present_time <= self.times[-1]:
            return
        self.pending_frames.append((present_time, received))

    def _record_frame(self, present_time, received):
        if self.times:
            delta = present_time - self.times[-1]
            if delta > FRAME_TIMEOUT_SECONDS:
                # Keep previously collected frame intervals for the whole-recording
                # 1% Low; only the 1-second FPS time window is restarted.
                self.times.clear()
            else:
                self.add_interval(delta)
        self.times.append(present_time)
        self.last_received = received
        while self.times[0] < present_time - 1:
            self.times.popleft()

    def add_interval(self, duration):
        if self.pending_ns is not None:
            self.pending_ns.append(max(1, round(duration * 1_000_000_000)))
            return
        # Standalone mode keeps the same slowest ceil(n / 100) statistic.
        target = (len(self.slow) + len(self.remaining)) // 100 + 1
        if self.slow and duration > self.slow[0]:
            displaced = heapq.heapreplace(self.slow, duration)
            self.slow_sum += duration - displaced
            duration = displaced
        heapq.heappush(self.remaining, -duration)
        if len(self.slow) < target:
            promoted = -heapq.heappop(self.remaining)
            heapq.heappush(self.slow, promoted)
            self.slow_sum += promoted

    def clear(self):
        self.pending_frames.clear()
        self.times.clear()
        if self.pending_ns is not None:
            self.pending_ns.clear()
        self.slow.clear()
        self.remaining.clear()
        self.slow_sum = 0.0
        self.segment += 1
        self.last_received = None

    def sample(self, now, device_time=None):
        if not self.available:
            return {"gameFPSStatus": "当前 iOS 版本的帧追踪尚未验证"}
        if self.error:
            return {"gameFPSStatus": "游戏帧追踪不可用"}
        if self.pid is None:
            return {"gameFPSStatus": "请在 iPhone 上打开所选应用"}
        # A delayed Sysmontap message can arrive after several seconds of
        # trace data. Reserve future frames for the corresponding device tick.
        # If even the oldest frame is more than a full sample timeout ahead,
        # the clocks aren't comparable. Fall back to arrival order instead of
        # growing a queue that the device timestamps can never drain.
        if device_time is not None and self.pending_frames:
            if not math.isfinite(device_time) or self.pending_frames[0][0] - device_time > SAMPLE_TIMEOUT_SECONDS:
                device_time = None
        new_frames = False
        while self.pending_frames and (device_time is None or self.pending_frames[0][0] <= device_time):
            self._record_frame(*self.pending_frames.popleft())
            new_frames = True
        if self.last_received is not None and now - self.last_received > FRAME_TIMEOUT_SECONDS:
            self.times.clear()
            self.last_received = None
        result = {}
        if self.pending_ns is not None:
            result["gameIntervalsNS"], self.pending_ns = self.pending_ns, []
        if len(self.slow) + len(self.remaining) >= LOW_MINIMUM_FRAMES:
            result["gameLowFPS"] = len(self.slow) / self.slow_sum
        if new_frames and len(self.times) >= 2:
            elapsed = self.times[-1] - self.times[0]
            if elapsed >= 0.75:
                result["gameFPS"] = (len(self.times) - 1) / elapsed
                return result
        result["gameFPSStatus"] = "等待游戏呈现帧"
        return result


def trace_version_supported(version):
    # The event layout is OS-specific. FrameTrace attributes callbacks to the
    # selected PID at runtime, regardless of the application's bundle ID.
    return (version or "").split(".")[:2] == ["27", "3"]


class FrameTrace:
    def __init__(self, fps):
        self.fps = fps
        self.thread_pids = {}
        self.remainder = b""
        self.has_header = False

    def feed(self, tap, data, received):
        if data.startswith(b"bplist"):
            tap._raise_if_tap_start_failed(data)
            return
        if data.startswith(STACKSHOT_HEADER):
            snapshots = tap.parse_stackshot(data).get("task_snapshots", {})
            for task in snapshots.values():
                pid = task.get("task_snapshot", {}).get("ts_pid")
                if pid is not None:
                    for tid in task.get("thread_snapshots", {}):
                        self.thread_pids[int(tid)] = pid
            return
        if data.startswith(RAW_VERSION2_BYTES):
            header = KdHeaderV2.parse(data[4:4 + KdHeaderV2.SIZE])
            start = 4 + KdHeaderV2.SIZE
            end = start + header.number_of_threads * KdThreadmap.SIZE
            aligned_end = end + (-end % V2_EVENTS_ALIGNMENT)
            if len(data) < aligned_end or not header.is_64bit:
                raise ValueError("Unsupported kernel trace header")
            for offset in range(start, end, KdThreadmap.SIZE):
                thread = KdThreadmap.parse(data[offset:offset + KdThreadmap.SIZE])
                self.thread_pids[thread.tid] = thread.pid
            if self.has_header:
                self.fps.clear()
            self.has_header = True
            self.remainder = b""
            data = data[aligned_end:]
        if not self.has_header:
            if data:
                raise ValueError("Unsupported kernel trace format")
            return
        data = self.remainder + data
        end = len(data) - len(data) % KD_BUF_SIZE
        self.remainder = data[end:]
        for event in from_kd_bufs(data[:end]):
            if event.debugid == PRESENTED_FRAME:
                pid = self.thread_pids.get(event.tid)
                if pid is not None and pid == self.fps.pid:
                    present_time = struct.unpack("<d", struct.pack("<Q", event.values[2]))[0]
                    self.fps.add_frame(pid, present_time, received)
            elif event.eventid == TRACE_DATA_NEWTHREAD:
                self.thread_pids[event.values[0]] = event.values[1]
            elif event.eventid == TRACE_DATA_EXEC or event.eventid == TRACE_DATA_THREAD_TERMINATE_PID:
                self.thread_pids[event.tid] = event.values[0]
            elif event.eventid == TRACE_LOST_EVENTS:
                self.fps.clear()


async def track_game_fps(dvt, fps):
    trace = FrameTrace(fps)
    loop = asyncio.get_running_loop()
    try:
        config = await asyncio.wait_for(CoreProfileSessionTap.get_time_config(dvt), 8)
        async with CoreProfileSessionTap(dvt, config, TRACE_FILTERS, sample_callstacks=False) as tap:
            while True:
                data = await tap._next_message()
                trace.feed(tap, data, loop.time())
    except Exception as error:
        # The optional trace may be occupied by another profiler.
        logging.getLogger(__name__).warning("Game frame trace failed: %s: %s", type(error).__name__, error)
        fps.clear()
        fps.error = True
