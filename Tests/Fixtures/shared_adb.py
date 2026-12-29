"""Two clients, one synthetic phone. No use of the machine's real ADB port."""
import base64
import os
from pathlib import Path
import re
import shutil
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading

USB = "serial9"
WIFI = "192.168.1.9:5555"
TLS = "adb-serial9-abcd._adb-tls-connect._tcp"
CHANNEL = "01234567-89ab-cdef-0123-456789abcdef"
BATTERY = b"voltage: 4000\ntemperature: 328\nstatus: 3\nXPIN_CURRENT=-500000\n"


def frame(kind, data):
    return struct.pack("<BI", kind, len(data)) + data


def packet(data):
    return b"%04x" % len(data) + data


def read(stream, length):
    data = stream.read(length)
    if len(data) != length:
        raise EOFError((length, len(data)))
    return data


def service(stream):
    header = stream.read(4)
    if not header:  # A cancelled poll may close before issuing a new service.
        return None
    assert len(header) == 4, "partial request header"
    return read(stream, int(header, 16)).decode()


class Phone:
    def __init__(self):
        self.cpu = 0
        self.uploads = []
        self.token = None
        self.stopped = set()
        self.samples = 0
        self.frames = 0
        self.observed = 0

    def shell(self, command, serial="serial9"):
        identity = f"XPIN_SERIAL={serial}\n".encode()
        if "XPIN_SERIAL=" in command and "XPIN_MODEL=" not in command:
            header, payload = command.split("\n", 1)
            assert "getprop ro.serialno" in header
            return frame(1, identity) + self.shell(payload, serial)
        if command == "echo observer":
            self.observed += 1
            output = b"ok\n"
        elif "XPIN_SERIAL=" in command:
            output = identity + b"XPIN_MODEL=Test\nXPIN_OS=15\n"
        elif command == "pm list packages -3":
            output = b"package:org.test\n"
        elif "XPinAppCatalog" in command:
            assert self.uploads[-1] in command
            output = 'XPIN_APP {"id":"org.test","name":"游戏"}\n'.encode()
        elif command == "echo 非 ASCII":
            return frame(2, b"warning!") + frame(1, "收到\n".encode()) + frame(3, b"\0")
        elif command == "exit 17":
            return frame(2, b"denied\n") + frame(3, b"\x11")
        elif "dumpsys battery" in command:
            self.samples += 1
            output = BATTERY.replace(b"500000", b"1500000") if serial == "other" else BATTERY
        elif "/proc/stat" in command:
            self.cpu += 1
            output = f"cpu {self.cpu * 10} 4 10 {self.cpu * 100} 2\n".encode()
        elif command == "dumpsys SurfaceFlinger --list":
            output = b"SurfaceView org.test/Main#1\n"
        elif "SurfaceFlinger --latency " in command:
            self.frames += 1
            output = b"16666666\n0 1000000000 0\n0 1016666666 0\n"
        elif command.startswith("umask 077; mkdir /data/local/tmp/xpin-perf-"):
            self.token = command.split("xpin-perf-")[1]
            output = b""
        elif "XPinRecorder" in command:
            assert self.token in command and self.uploads[-1] in command
            output = f"{self.token} 1000000000 {CHANNEL}\n".encode()
        elif ": > stop" in command:
            assert self.token in command
            self.stopped.add(self.token)
            output = b""
        elif command == "incomplete":
            return frame(1, b"partial")
        else:
            raise AssertionError(command)
        return frame(1, output) + frame(3, b"\0")

    def archive(self, name, contents):
        path, mode = name.decode().split(",")
        assert int(mode) == 0o100644
        assert re.fullmatch(r"/data/local/tmp/xpin-(apps-[A-F0-9]+\.zip|perf-[A-F0-9-]+/worker\.zip)", path)
        assert contents == b"a" * 131073
        self.uploads.append(path)

    def recorder(self, request):
        assert request.startswith(self.token.encode() + b" ")
        if request.endswith(b" ping\n"):
            return b"OK\n"
        assert request.endswith(b" b 0\n")
        return (f"XPHEAD {self.token} 0\nXP1|{self.token}|0|1100000000|b|"
                f"{base64.b64encode(BATTERY).decode()}||end\nXPEND\n").encode()


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(5)
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        try:
            self.exchange()
        except (ConnectionResetError, BrokenPipeError):
            # The sampler closes its own in-flight socket on cancellation.
            pass
        except Exception as exc:
            self.server.errors.append(repr(exc))

    def exchange(self):
        host = self.server
        phone = host.phone
        command = service(self.rfile)
        if command is None:
            return
        if command == "host:version":
            # Exercise a partial version response, including the reported 0027.
            self.wfile.write(b"OK")
            version = host.version
            if (host.work / "change-protocol").exists():
                version = 41 if version == 39 else 39
            self.wfile.write(b"AY0004%04x" % version)
        elif command == "host:devices-l":
            devices = "".join(f"{sn} device model:Test transport_id:{tid}\n" for tid, sn in host.links.items())
            self.wfile.write(b"OKAY" + packet(devices.encode()))
        elif command == "host:mdns:services":
            assert host.version == 41
            self.wfile.write(b"OKAY" + packet(b"adb-serial9-abcd _adb-tls-connect._tcp 192.168.1.9:47111\n"))
        elif command.startswith("host-transport-id:") and command.endswith(":get-serialno"):
            serial = host.links[int(command.split(":")[1])]
            if (host.work / "reused-id").exists():
                serial = "replacement"
            self.wfile.write(b"OKAY" + packet(serial.encode()))
        elif command.startswith("host:transport-id:") or command == "host:transport:" + USB:
            tid = 12 if command == "host:transport:" + USB else int(command.split(":")[-1])
            assert tid in host.links
            self.wfile.write(b"OKAY")
            name = service(self.rfile)
            if name is None:
                return  # Cancellation or a failed serial check after selection.
            self.wfile.write(b"OKAY")
            if name.startswith("shell,v2,raw:"):
                cmd = name.split(":", 1)[1]
                if cmd == "stall":
                    assert self.rfile.read(1) == b""
                    return
                if "XPIN_SERIAL=" in cmd:
                    host.active.set()
                # Same host:version, serial-as-endpoint, model and transport-id.
                switched = tid == 19 and (host.work / "other-phone").exists()
                reply = phone.shell(cmd, "other" if switched else "serial9")
                self.wfile.write(reply[:3])
                self.wfile.write(reply[3:])
            elif name == "sync:":
                contents = bytearray()
                while True:
                    tag, n = struct.unpack("<4sI", read(self.rfile, 8))
                    if tag == b"DONE":
                        break
                    assert n <= 65536
                    if tag == b"SEND":
                        filename = read(self.rfile, n)
                    else:
                        assert tag == b"DATA"
                        contents += read(self.rfile, n)
                phone.archive(filename, contents)
                self.wfile.write(b"OKAY" + bytes(4))
            elif name == "localabstract:xpin-" + CHANNEL:
                self.wfile.write(phone.recorder(self.rfile.readline()))
            else:
                raise AssertionError(name)
        else:
            # Includes kill, disconnect, reconnect, forwarding and pair/connect.
            raise AssertionError(command)


def observer(port, tid):
    with socket.create_connection(("127.0.0.1", port), timeout=2) as link:
        with link.makefile("rb") as stream:
            link.sendall(packet(f"host:transport-id:{tid}".encode()))
            assert read(stream, 4) == b"OKAY"
            link.sendall(packet(b"shell,v2,raw:echo observer"))
            assert read(stream, 4) == b"OKAY"
            assert stream.read() == frame(1, b"ok\n") + frame(3, b"\0")


def run_client(binary, work, port, version, fixture="smart"):
    shutil.copy2(Path(__file__).with_name("adb"), work / "adb")
    (work / "adb").chmod(0o700)
    env = dict(os.environ, ANDROID_ADB_SERVER_PORT=str(port), ANDROID_ADB_SERVER_ADDRESS="127.0.0.1",
               CFFIXED_USER_HOME=str(work), XPIN_ADB_FIXTURE=fixture)
    env.pop("ADB_SERVER_SOCKET", None)
    subprocess.run([binary, str(work), "--shared-adb", str(version)], env=env, check=True, timeout=25)
    routes = work / "routes"
    assert not routes.exists() or "shared " not in routes.read_text(), "CLI on public port"


def test(binary, version):
    with tempfile.TemporaryDirectory() as folder, socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler) as host:
        host.work, host.version, host.phone = Path(folder), version, Phone()
        host.links = {12: USB, 19: WIFI}
        if version == 41:
            host.links[20] = TLS
        host.errors, host.active = [], threading.Event()
        port = host.server_address[1]
        threading.Thread(target=host.serve_forever, args=(0.03,), daemon=True).start()
        stop, ready = threading.Event(), threading.Event()

        def other_client():
            if version == 41 and not host.active.wait(4):
                return
            try:
                while not stop.is_set():
                    observer(port, 12)
                    ready.set()
                    stop.wait(0.035)
            except Exception as exc:
                host.errors.append(repr(exc))

        peer = threading.Thread(target=other_client, daemon=True)
        if version != 42:
            peer.start()
            if version == 39:
                assert ready.wait(3)
        try:
            run_client(binary, host.work, port, version)
            if version != 42:
                observer(port, 12)  # The original daemon remains usable after XPin quits.
                assert host.phone.samples >= 8 and host.phone.frames > 0 and host.phone.observed >= 5
                assert len(host.phone.stopped) == 2 and len(host.phone.uploads) == 3
        finally:
            stop.set()
            if peer.is_alive():
                peer.join(timeout=2)
            host.shutdown()
            assert not host.errors, host.errors
        print(f"PASS shared ADB {version}, samples={host.phone.samples}, parallel reads={host.phone.observed}")


if __name__ == "__main__":
    for protocol in [39, 41, 42]:
        test(sys.argv[1], protocol)
