"""Read-only performance telemetry on a user-trusted iPhone."""

import argparse
import asyncio
import dataclasses
import json
import re
import signal
import socket
import subprocess
import sys
import time
from contextlib import AsyncExitStack, asynccontextmanager
from importlib.metadata import version
from pathlib import PurePosixPath

from pymobiledevice3.bonjour import iter_browse_service, MOBDEV2_SERVICE_NAME
from pymobiledevice3.exceptions import (
    AlreadyMountedError, DeveloperModeIsNotEnabledError, InvalidServiceError,
    NotPairedError, NotTrustedError, PairingError, NoDeviceConnectedError, DeviceNotFoundError,
)
from pymobiledevice3.lockdown import (
    TcpLockdownClient, _known_lockdown_pair_records,
    create_using_usbmux, create_using_mobdev2, get_mobdev2_lockdowns,
)
from pymobiledevice3.remote.rsd_tunnel import PreferredRsdTunnel
from pymobiledevice3.remote.tunnel_service import CoreDeviceTunnelProxy
from pymobiledevice3.remote.userspace_tunnel import TunnelProvider, UserspaceRsdTunnel
from pymobiledevice3.service_connection import ServiceConnection
from pymobiledevice3.services.dvt.instruments.device_info import DeviceInfo
from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
from pymobiledevice3.services.dvt.instruments.process_control import ProcessControl
from pymobiledevice3.services.dvt.instruments.sysmontap import Sysmontap
from pymobiledevice3.services.installation_proxy import InstallationProxyService
from pymobiledevice3.services.mobile_image_mounter import MobileImageMounterService, auto_mount
from pymobiledevice3.usbmux import list_devices

from game_fps import GameFPS, SAMPLE_TIMEOUT_SECONDS, trace_version_supported, track_game_fps
from power import PowerReadings, track_battery


def emit(value):
    print(json.dumps(value, ensure_ascii=False, allow_nan=False), flush=True)


_RESET_REQUESTED = None


async def read_reset_commands():
    """Read optional reset commands from stdin (used by XPinPerfTest)."""
    global _RESET_REQUESTED
    if sys.stdin is None or sys.stdin.isatty():
        return
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    protocol = asyncio.StreamReaderProtocol(reader)
    try:
        await loop.connect_read_pipe(lambda: protocol, sys.stdin)
    except Exception:
        return
    while True:
        line = await reader.readline()
        if not line:
            return
        fields = line.split()
        if len(fields) == 2 and fields[0] == b"reset" and fields[1].isdigit():
            _RESET_REQUESTED = int(fields[1])


def describe_phone(phone, serial, wifi=False):
    model = phone.all_values.get("ProductType", "iPhone")
    if not model.startswith(("iPhone", "iPad")):
        return None
    system = phone.all_values.get("ProductVersion")
    name = f"{model} · iOS {system}" if system else model
    return {"id": f"wifi:{serial}" if wifi else serial,
            "state": "device" if phone.paired else "unauthorized",
            "model": name, "transport": "Wi-Fi" if wifi else "USB", "platform": "iPhone"}


async def describe_device(device):
    wifi = device.is_network
    try:
        async with asyncio.timeout(3):
            async with await create_using_usbmux(serial=device.serial, connection_type=device.connection_type,
                                                autopair=False) as phone:
                return describe_phone(phone, device.serial, wifi)
    except (PairingError, NotPairedError, NotTrustedError):
        if wifi:
            return None
        return {"id": device.serial, "state": "unauthorized", "model": "iPhone", "transport": "USB",
                "platform": "iPhone"}


WIFI_PORT = 62078
WIFI_CONNECT_TIMEOUT = 8
WIFI_SCAN_CONNECT_TIMEOUT = 4
WIFI_TYPE = MOBDEV2_SERVICE_NAME.removesuffix(".local.")
WIFI_DOMAIN = "local."


def _dns_sd(arguments, seconds):
    """Run macOS's mDNS browser briefly; its system cache sees Wi-Fi records that
    pymobiledevice3's own multicast listener intermittently misses."""
    try:
        completed = subprocess.run(["/usr/bin/dns-sd", *arguments], stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, timeout=seconds, text=True)
        return completed.stdout
    except subprocess.TimeoutExpired as error:
        output = error.stdout or ""
        return output.decode(errors="replace") if isinstance(output, bytes) else output
    except OSError:
        return ""


def _wifi_hosts_from_hostname(hostname):
    hosts = []
    if hostname:
        try:
            for info in socket.getaddrinfo(hostname, None, socket.AF_INET, socket.SOCK_STREAM):
                if info[4][0] not in hosts:
                    hosts.append(info[4][0])
        except OSError:
            pass
    hosts.sort(key=lambda host: host.startswith("169.254."))
    return hosts


async def system_wifi_hosts():
    browse = await asyncio.to_thread(_dns_sd, ["-B", WIFI_TYPE, WIFI_DOMAIN], 0.5)
    instances = []
    for line in browse.splitlines():
        match = re.search(r"_apple-mobdev2\._tcp\.\s+(.+?)\s*$", line)
        if " Add " in line and match and match.group(1) not in instances:
            instances.append(match.group(1))

    def resolve(instance):
        lookup = _dns_sd(["-L", instance, WIFI_TYPE, WIFI_DOMAIN], 0.5)
        hostname = None
        for line in lookup.splitlines():
            match = re.search(r"can be reached at (.+?):\d+", line)
            if match:
                hostname = match.group(1).rstrip(".")
                break
        return _wifi_hosts_from_hostname(hostname)

    # Resolve concurrent adverts together, rather than spending the entire
    # discovery budget waiting for one unreachable handset at a time.
    groups = await asyncio.gather(*(asyncio.to_thread(resolve, item) for item in instances))
    return list(dict.fromkeys(tuple(group) for group in groups if group))


async def wifi_host_lists():
    hosts = await system_wifi_hosts()
    if hosts:
        return hosts
    groups = await asyncio.gather(*(asyncio.to_thread(wifi_hosts, item) for item in await wifi_instances()))
    return [hosts for hosts in groups if hosts]


def wifi_hosts(instance):
    """Candidate hosts for a mobdev2 advert, preferring the Wi-Fi address to the cable's link-local one."""
    hosts = []

    def add(host):
        if host and host not in hosts:
            hosts.append(host)

    # pymobiledevice3's own mDNS listener can miss the Wi-Fi interface's A record. The
    # system resolver sees the same .local name, so ask it for every IPv4 address.
    if instance.host:
        try:
            for info in socket.getaddrinfo(instance.host, None, socket.AF_INET, socket.SOCK_STREAM):
                add(info[4][0])
        except OSError:
            pass
    for address in instance.addresses:
        if ":" not in address.ip:
            add(address.ip)
    hosts.sort(key=lambda host: host.startswith("169.254."))
    return hosts


async def wifi_instances():
    instances = []
    browse = iter_browse_service(MOBDEV2_SERVICE_NAME, timeout=2)
    try:
        async for instance in browse:
            if not instance.host:
                continue
            instances.append(instance)
    except (OSError, TimeoutError):
        pass
    finally:
        await browse.aclose()
    return instances


async def wifi_pair_records(udid=None):
    try:
        return await _known_lockdown_pair_records(udid, None)
    except Exception:
        return []


async def connect_wifi_host(host, records, timeout=WIFI_CONNECT_TIMEOUT):
    for record in records or [None]:
        try:
            service = await ServiceConnection.create_using_tcp(
                host, WIFI_PORT, keep_alive=True, create_connection_timeout=timeout)
            try:
                phone = await TcpLockdownClient.create(
                    service, pair_record=record, autopair=False, hostname=host, keep_alive=True)
            except BaseException:
                await service.close()
                raise
        except Exception:
            continue
        if phone.paired:
            return phone
        await phone.close()
    return None


async def wifi_devices(known_udid=None, excluded=()):
    found = {}
    complete = True

    async def inspect(hosts):
        for host in hosts:
            phone = await connect_wifi_host(host, records, WIFI_SCAN_CONNECT_TIMEOUT)
            if phone is None:
                continue
            try:
                item = describe_phone(phone, phone.udid, True)
                if item and item["id"] not in excluded:
                    found[item["id"]] = item
            finally:
                await phone.close()
            return

    try:
        async with asyncio.timeout(5.8):
            records = await wifi_pair_records(known_udid)
            # Bonjour advertisements may use a private MAC. Never offer an
            # explicitly disconnected phone's pairing record on a rescan.
            if excluded and records:
                blocked = await asyncio.gather(*(wifi_pair_records(key.removeprefix("wifi:")) for key in excluded))
                records = [record for record in records if not any(record in group for group in blocked)]
            if records:
                groups = await wifi_host_lists()
                results = await asyncio.gather(*(inspect(hosts) for hosts in groups), return_exceptions=True)
                complete = not any(isinstance(result, Exception) for result in results)
            if not found and not excluded:
                # This fallback uses every pairing record, including excluded ones.
                async with asyncio.timeout(3):
                    async for _, phone in get_mobdev2_lockdowns(only_paired=True, timeout=1.5):
                        async with phone:
                            if phone.udid:
                                item = describe_phone(phone, phone.udid, True)
                                if item:
                                    found[item["id"]] = item
    except (TimeoutError, OSError):
        complete = False
    return list(found.values()), complete


async def devices(known_udid=None, excluded=()):
    known_udid = known_udid.removeprefix("wifi:") if known_udid else None
    excluded = set(excluded)
    skip_wifi = {key for key in excluded if key.startswith("wifi:")}

    # A slow Bonjour host must not discard a successful USB enumeration.
    async def usbmux_items():
        found = await list_devices()
        if excluded:
            found = [d for d in found if (f"wifi:{d.serial}" if d.is_network else d.serial) not in excluded]
        descriptions = await asyncio.gather(*(describe_device(device) for device in found),
                                            return_exceptions=True)
        complete = not any(isinstance(item, Exception) and not device.is_network
                           for device, item in zip(found, descriptions))
        return [item for item in descriptions if isinstance(item, dict)], complete

    usb, wifi = await asyncio.gather(
        asyncio.wait_for(usbmux_items(), timeout=5),
        asyncio.wait_for(wifi_devices(known_udid, skip_wifi), timeout=6),
        return_exceptions=True,
    )
    if isinstance(usb, Exception) and isinstance(wifi, Exception):
        raise usb
    usb_items, usb_complete = usb if isinstance(usb, tuple) else ([], False)
    wifi_items, wifi_complete = wifi if isinstance(wifi, tuple) else ([], False)
    by_id = {item["id"]: item for item in usb_items + wifi_items if item["id"] not in excluded}
    emit({"devices": list(by_id.values()), "usbComplete": usb_complete, "wifiComplete": wifi_complete})


async def open_wifi(serial):
    try:
        phone = await create_using_usbmux(serial=serial, connection_type="Network", autopair=False)
        if phone.paired:
            return phone
        await phone.close()
    except (NoDeviceConnectedError, DeviceNotFoundError):
        pass
    except Exception:
        # usbmuxd can keep a stale Wi-Fi entry that no longer answers; try the LAN address.
        pass

    # usbmuxd can drop its Wi-Fi entry after an interruption. Connect straight to the LAN
    # address instead, with a longer timeout than pymobiledevice3's one-second default.
    records = await wifi_pair_records(serial)
    if records:
        for hosts in await wifi_host_lists():
            for host in hosts:
                phone = await connect_wifi_host(host, records)
                if phone is None:
                    continue
                if serial and phone.udid != serial:
                    await phone.close()
                    continue
                return phone

    # Last resort: the Bonjour-only path (also covers older iOS releases).
    return await create_using_mobdev2(udid=serial, timeout=5)


@asynccontextmanager
async def trusted_device(target):
    if target.startswith("wifi:"):
        phone = await open_wifi(target.removeprefix("wifi:"))
    else:
        phone = await create_using_usbmux(serial=target, connection_type="USB", autopair=False)
    async with phone:
        if not phone.paired:
            raise NotPairedError()
        yield phone


def _app_version(info):
    short = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    if short and build and short != build:
        return f"{short}({build})"
    return short or build


async def applications(serial):
    async with trusted_device(serial) as phone, InstallationProxyService(phone) as service:
        apps = await service.get_apps(application_type="User")
    emit([
        {"id": bundle,
         "name": info.get("CFBundleDisplayName") or info.get("CFBundleName") or bundle,
         "version": _app_version(info)}
        for bundle, info in apps.items()
    ])


async def mount_if_absent(provider):
    try:
        await auto_mount(provider)
    except AlreadyMountedError:
        # Leave the current image in place. Compatibility errors surface when opening DVT.
        pass


@asynccontextmanager
async def developer_provider(phone, target):
    wifi = target.startswith("wifi:")
    serial = target.removeprefix("wifi:")

    async def wifi_provider():
        # Reuse the Wi-Fi lockdown that trusted_device already opened. A second client
        # starts a second heartbeat; the iPhone drops all services when one goes away.
        return TunnelProvider(await CoreDeviceTunnelProxy.create(phone), None)

    def tunnel():
        if wifi:
            return UserspaceRsdTunnel(provider_factory=wifi_provider)
        return PreferredRsdTunnel(serial=serial, autopair=False)

    major = int(phone.product_version.split(".")[0])
    if major >= 16 and not await phone.get_developer_mode_status():
        raise DeveloperModeIsNotEnabledError()

    if major < 17:
        async with MobileImageMounterService(phone) as mounter:
            mounted = await mounter.is_image_mounted("Developer")
        if not mounted:
            emit({"status": "正在准备 Apple 开发者磁盘映像…"})
            await mount_if_absent(phone)
        yield phone
        return

    async with tunnel() as rsd:
        try:
            rsd.get_service_port(DvtProvider.RSD_SERVICE_NAME)
        except InvalidServiceError:
            emit({"status": "正在准备 Apple 开发者磁盘映像…"})
            # auto_mount selects the signed image and transport for this iOS version.
            await mount_if_absent(rsd)
        else:
            yield rsd
            return
    # Service discovery refreshes when a new connection is established.
    async with tunnel() as rsd:
        yield rsd


async def find_pid(control, device_info, bundle, app_path=None, executable=None):
    pid = await control.process_identifier_for_bundle_identifier(bundle)
    if pid:
        return int(pid)
    for process in await device_info.proclist():
        if process.get("bundleIdentifier") == bundle:
            return int(process["pid"])
        if app_path and executable and process.get("name") == executable:
            path = await device_info.execname_for_pid(process["pid"])
            expected = PurePosixPath(app_path.removeprefix("/private")).joinpath(executable)
            if path and PurePosixPath(path.removeprefix("/private")) == expected:
                return int(process["pid"])
    return None


async def iter_timed_samples(tap):
    """Yield Sysmontap process rows with their device end timestamp and system CPU usage."""
    system_cpu = None
    first_system_sample = True
    async for row in tap:
        if not isinstance(row, dict):
            continue
        if "Processes" not in row:
            usage = row.get("SystemCPUUsage")
            count = row.get("CPUCount")
            total = usage.get("CPU_TotalLoad") if isinstance(usage, dict) else None
            if isinstance(total, (int, float)) and isinstance(count, (int, float)) and count > 0:
                # The first system row is a partial startup interval (EnabledCPUs is not
                # yet the full core count), so wait for the next full sample.
                if first_system_sample:
                    first_system_sample = False
                    continue
                system_cpu = max(0.0, min(100.0, float(total) / float(count)))
            continue
        entries = [dataclasses.asdict(tap.process_attributes_cls(*info))
                   for info in row["Processes"].values()]
        yield entries, row.get("EndMachAbsTime"), system_cpu
        system_cpu = None


def mach_tick_seconds(info):
    """Seconds per Mach tick from DeviceInfo.mach_time_info(), or None if unavailable."""
    try:
        if isinstance(info, dict):
            numer = int(info.get("numer") or info.get("numerator"))
            denom = int(info.get("denom") or info.get("denominator"))
        else:
            numer, denom = int(info[1]), int(info[2])
        if numer > 0 and denom > 0:
            return numer / denom / 1_000_000_000
        return None
    except (TypeError, ValueError, IndexError, KeyError, ZeroDivisionError):
        return None


async def stream_metrics(tap, control, device_info, bundle, app_path, executable, game_fps, power):
    global _RESET_REQUESTED
    samples = iter_timed_samples(tap)
    loop = asyncio.get_running_loop()
    tick = None
    try:
        tick = mach_tick_seconds(await device_info.mach_time_info())
    except Exception:
        pass
    first_end = None
    first_time = None
    battery_since = float("-inf")
    pid = None
    next_lookup = 0
    try:
        while True:
            entries, end, system_cpu = await asyncio.wait_for(anext(samples), timeout=SAMPLE_TIMEOUT_SECONDS)
            sampled_at = time.time()
            received = loop.time()
            if _RESET_REQUESTED is not None:
                reset_id, _RESET_REQUESTED = _RESET_REQUESTED, None
                game_fps.clear()
                battery_since = received
                first_end = first_time = None
                # This interval straddled the reset. Acknowledge without appending it.
                emit({"resetID": reset_id})
                continue
            if received >= next_lookup:
                pid = await asyncio.wait_for(find_pid(control, device_info, bundle, app_path, executable), timeout=5)
                game_fps.select_process(pid)
                next_lookup = loop.time() + 2
            process = next((entry for entry in entries if pid and entry.get("pid") == pid), None)
            now = loop.time()
            if first_time is None:
                first_time, first_end = received, end
            elapsed = received - first_time
            if tick and first_end is not None and end is not None:
                elapsed = max(0.0, (end - first_end) * tick)
            # The frame trace reports presentation times in device seconds.
            # Delimit batches with the absolute end of this Sysmontap interval.
            device_time = end * tick if tick and end is not None and end > 0 else None
            event = game_fps.sample(now, device_time=device_time) | power.sample(now, since=battery_since)
            event.update(elapsed=elapsed, sampledAt=sampled_at, cpu=system_cpu,
                         gameSegment=game_fps.segment)
            if process is None:
                event["status"] = "请在 iPhone 上打开所选应用"
            else:
                event["pid"] = pid
            emit(event)
    finally:
        await samples.aclose()


async def sample(serial, bundle, frame_batches=False):
    async with AsyncExitStack() as stack:
        async with asyncio.timeout(120):
            phone = await stack.enter_async_context(trusted_device(serial))
            async with InstallationProxyService(phone) as service:
                app = (await service.get_apps(bundle_identifiers=[bundle])).get(bundle, {})
            if not app:
                raise ValueError("设备上找不到指定的应用")
            provider = await stack.enter_async_context(developer_provider(phone, serial))
            dvt = await stack.enter_async_context(DvtProvider(provider))
            control = await stack.enter_async_context(ProcessControl(dvt))
            device_info = await stack.enter_async_context(DeviceInfo(dvt))
            # Use the Instruments configuration negotiated by the library.
            tap = await stack.enter_async_context(await Sysmontap.create(dvt, interval=1000))

        fps = GameFPS(trace_version_supported(phone.product_version), frame_batches=frame_batches)
        power = PowerReadings()
        tasks = [asyncio.create_task(track_battery(phone, power))]
        if fps.available:
            tasks.append(asyncio.create_task(track_game_fps(dvt, fps)))
        if sys.stdin is not None and not sys.stdin.isatty():
            tasks.append(asyncio.create_task(read_reset_commands()))
        try:
            await stream_metrics(tap, control, device_info, bundle, app.get("Path"),
                                 app.get("CFBundleExecutable"), fps, power)
        finally:
            for task in tasks:
                task.cancel()
            try:
                await asyncio.wait_for(asyncio.gather(*tasks, return_exceptions=True), timeout=5)
            except TimeoutError:
                # A task that swallowed its first cancellation can only be stopped by cancelling again.
                for task in tasks:
                    if not task.done():
                        task.cancel()
                try:
                    await asyncio.wait_for(asyncio.gather(*tasks, return_exceptions=True), timeout=2)
                except TimeoutError:
                    pass


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["check", "devices", "apps", "sample"])
    parser.add_argument("udid", nargs="?")
    parser.add_argument("bundle", nargs="?")
    parser.add_argument("--frame-batches", action="store_true")
    parser.add_argument("--exclude", action="append", default=[])
    args = parser.parse_args()
    task = asyncio.current_task()
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, task.cancel)
    try:
        if args.command == "check":
            emit({"version": version("pymobiledevice3")})
        elif args.command == "devices":
            async with asyncio.timeout(7):
                await devices(args.udid, args.exclude)
        elif args.command == "apps":
            async with asyncio.timeout(15):
                await applications(args.udid)
        else:
            await sample(args.udid, args.bundle, args.frame_batches)
    except asyncio.CancelledError:
        return
    except DeveloperModeIsNotEnabledError:
        emit({"error": "请在 iPhone 的「隐私与安全性」中启用开发者模式"})
    except (PairingError, NotPairedError, NotTrustedError):
        emit({"error": "请解锁 iPhone 并选择「信任此电脑」"})
    except TimeoutError:
        emit({"error": "iPhone 响应超时，请检查 USB 或 Wi-Fi 连接与开发者模式"})
    except Exception as error:
        emit({"error": f"{type(error).__name__}: {error}"})
    else:
        return
    raise SystemExit(1)


if __name__ == "__main__":
    asyncio.run(main())
