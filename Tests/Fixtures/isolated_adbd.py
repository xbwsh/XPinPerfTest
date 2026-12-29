"""Optional integration with a real platform-tools daemon and a loopback-only adbd."""
import os
from pathlib import Path
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time

from shared_adb import CHANNEL, Phone, observer, packet, read, run_client


class Device(socketserver.StreamRequestHandler):
    """Minimal device-side multiplexing for shell v2, sync SEND and the recorder."""

    def send(self, tag, local, remote, data=b""):
        magic = int.from_bytes(tag, "little") ^ 0xffffffff
        self.wfile.write(struct.pack("<4s5I", tag, local, remote, len(data), sum(data), magic) + data)

    def handle(self):
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.channels = {}
        try:
            while True:
                header = self.rfile.read(24)
                if not header:
                    return
                tag, remote, local, length, _, _ = struct.unpack("<4s5I", header)
                assert length <= 1024 * 1024
                data = read(self.rfile, length)
                if tag == b"CNXN":
                    self.send(b"CNXN", 0x01000001, 1024 * 1024,
                              b"device::ro.product.name=fixture;ro.product.model=Test;"
                              b"ro.product.device=test;features=shell_v2,cmd,stat_v2;\0")
                elif tag == b"OPEN":
                    local = remote + 1000
                    name = data.rstrip(b"\0").decode()
                    self.channels[local] = (name, bytearray())
                    self.send(b"OKAY", local, remote)
                    if name.startswith("shell,v2,raw:"):
                        self.send(b"WRTE", local, remote, self.server.phone.shell(name.split(":", 1)[1]))
                    else:
                        assert name in ("sync:", "localabstract:xpin-" + CHANNEL), name
                elif tag == b"WRTE":
                    self.send(b"OKAY", local, remote)
                    name, buf = self.channels[local]
                    buf.extend(data)
                    if name == "sync:" and self.upload(buf):
                        self.send(b"WRTE", local, remote, b"OKAY" + bytes(4))
                    elif name.startswith("localabstract:") and buf.endswith(b"\n"):
                        self.send(b"WRTE", local, remote, self.server.phone.recorder(bytes(buf)))
                elif tag == b"OKAY":
                    self.send(b"CLSE", local, remote)
                elif tag == b"CLSE":
                    self.channels.pop(local, None)
                else:
                    raise AssertionError(tag)
        except (ConnectionResetError, BrokenPipeError):
            return
        except Exception as error:
            self.server.errors.append(repr(error))
            raise

    def upload(self, buf):
        offset, contents = 0, bytearray()
        while len(buf) - offset >= 8:
            op, length = struct.unpack_from("<4sI", buf, offset)
            offset += 8
            if op == b"DONE":
                self.server.phone.archive(filename, contents)
                return True
            assert length <= 65536
            if len(buf) - offset < length:
                break
            if op == b"SEND":
                filename = buf[offset:offset + length]
            else:
                assert op == b"DATA"
                contents += buf[offset:offset + length]
            offset += length
        return False


def query(port, command):
    with socket.create_connection(("127.0.0.1", port), timeout=3) as link:
        with link.makefile("rb") as stream:
            link.sendall(packet(command.encode()))
            assert read(stream, 4) == b"OKAY"
            return read(stream, int(read(stream, 4), 16))


def test(adb, binary):
    with tempfile.TemporaryDirectory() as tmp, socketserver.ThreadingTCPServer(("127.0.0.1", 0), Device) as fake:
        fake.daemon_threads = True
        fake.phone, fake.errors = Phone(), []
        threading.Thread(target=fake.serve_forever, daemon=True).start()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        assert port > 1024 and port != 5037
        env = dict(os.environ, ADB_USB="0", ADB_EMU="0", ADB_MDNS="0", ADB_MDNS_AUTO_CONNECT="0",
                   ADB_LOCAL_TRANSPORT_MAX_PORT="0", HOME=tmp, CFFIXED_USER_HOME=tmp,
                   ANDROID_USER_HOME=tmp, ANDROID_ADB_SERVER_PORT=str(port))
        for key in ("ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_ADDRESS", "ADB_VENDOR_KEYS", "ANDROID_SERIAL"):
            env.pop(key, None)
        proc = subprocess.Popen([adb, "-L", f"tcp:{port}", "--one-device", "xpin-no-usb-test", "server", "nodaemon"],
                                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        stop = threading.Event()
        try:
            for _ in range(150):
                assert proc.poll() is None
                try:
                    version = query(port, "host:version")
                    break
                except ConnectionRefusedError:
                    time.sleep(0.02)
            else:
                raise TimeoutError("isolated ADB did not start")
            assert version == b"0029" and not query(port, "host:devices-l").strip()
            owner = subprocess.check_output(["/usr/sbin/lsof", "-nP", "-a", "-p", str(proc.pid),
                                             f"-iTCP:{port}", "-sTCP:LISTEN", "-t"])
            assert int(owner.strip()) == proc.pid
            target = "127.0.0.1:" + str(fake.server_address[1])
            assert b"connected to" in query(port, "host:connect:" + target)
            links = query(port, "host:devices-l")
            assert len(links.splitlines()) == 1 and target.encode() in links
            tid = int(links.split(b"transport_id:")[1].split()[0])

            def other_client():
                try:
                    while not stop.is_set():
                        observer(port, tid)
                        stop.wait(0.035)
                except Exception as error:
                    fake.errors.append(repr(error))

            peer = threading.Thread(target=other_client, daemon=True)
            peer.start()
            run_client(binary, Path(tmp), port, 41, "real")
            stop.set()
            peer.join(timeout=3)
            observer(port, tid)
            assert proc.poll() is None and not fake.errors, fake.errors
            assert query(port, "host:devices-l") == links
            phone = fake.phone
            assert phone.samples == 6 and phone.frames > 0 and phone.observed >= 5
            assert len(phone.stopped) == 2 and len(phone.uploads) == 3
            print(f"PASS real ADB kept PID and device, {phone.observed} peer reads, 2 recorder sessions cleaned up")
        finally:
            stop.set()
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=4)
            fake.shutdown()


if __name__ == "__main__":
    test(sys.argv[1], sys.argv[2])
