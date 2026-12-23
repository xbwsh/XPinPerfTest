#!/usr/bin/env python3
"""Publish XPinPerfTest release assets to Gitee using ~/.config/xpinperftest/gitee-token."""
import argparse
import base64
import hashlib
import json
import os
import platform
import plistlib
import re
import subprocess
import tempfile
import zipfile
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

OWNER = "xbwsh"
REPO = "XPinPerfTest"
API = f"https://gitee.com/api/v5/repos/{OWNER}/{REPO}"


def token():
    value = os.environ.get("GITEE_TOKEN", "").strip()
    if value:
        return value
    path = Path.home() / ".config/xpinperftest/gitee-token"
    if path.is_file():
        return path.read_text().strip()
    raise SystemExit("缺少 Gitee 令牌：请写入 ~/.config/xpinperftest/gitee-token 或设置 GITEE_TOKEN")


def api(method, path, payload=None, raw=False):
    url = f"{API}/{path}"
    data = json.dumps(payload).encode() if payload is not None else None
    headers = {"Content-Type": "application/json"} if data else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            body = response.read()
            return response.status, (body.decode("utf-8", "replace") if raw else json.loads(body or b"{}"))
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode("utf-8", "replace")[:400]


def upload(release_id, path, access_token):
    boundary = "----XPinBoundary" + uuid.uuid4().hex
    parts = []

    def field(name, value):
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n{value}\r\n'.encode())

    def file_field(name, filename, content):
        parts.append(
            f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'
            f'Content-Type: application/octet-stream\r\n\r\n'.encode() + content + b"\r\n"
        )

    field("access_token", access_token)
    file_field("file", path.name, path.read_bytes())
    parts.append(f"--{boundary}--\r\n".encode())
    url = f"{API}/releases/{release_id}/attach_files"
    req = urllib.request.Request(
        url, data=b"".join(parts), method="POST",
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
    )
    with urllib.request.urlopen(req, timeout=180) as response:
        return json.loads(response.read().decode())


def release_files(version, arch):
    """Validate every local artifact before creating or changing a release."""
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,3}", version):
        raise SystemExit("版本号格式有误")
    stem = Path("dist") / f"XPinPerfTest-{version}-{arch}"
    dmg = Path(f"{stem}.dmg")
    archive = Path(f"{stem}.zip")
    files = [dmg, Path(f"{archive}.sha256"), Path(f"{archive}.sig"), archive]
    for path in files:
        if not path.is_file() or not path.stat().st_size:
            raise SystemExit(f"缺少发布文件或文件为空: {path}")
    with tempfile.TemporaryDirectory() as tmp:
        key_source = (Path(__file__).resolve().parents[1] / "Sources/XPinPerfTest/Updater.swift").read_text()
        key = re.search(r'updatePublicKeyBase64 = "([^"]+)"', key_source)
        if not key:
            raise SystemExit("找不到内置更新公钥")
        # SubjectPublicKeyInfo for the same raw Ed25519 public key used by the app.
        public = Path(tmp) / "public.der"
        public.write_bytes(bytes.fromhex("302a300506032b6570032100") + base64.b64decode(key[1], validate=True))
        default = "/opt/homebrew/bin/openssl"
        openssl = (os.environ.get("XPIN_OPENSSL")
                   or (default if Path(default).exists() else "openssl"))
        checksum = Path(f"{archive}.sha256").read_text().strip().lower()
        if hashlib.sha256(archive.read_bytes()).hexdigest() != checksum:
            raise SystemExit(f"{archive.name} 与 SHA-256 摘要不符")
        subprocess.run([openssl, "pkeyutl", "-verify", "-pubin", "-keyform", "DER",
                        "-inkey", public, "-rawin", "-in", archive, "-sigfile", f"{archive}.sig"], check=True)
        with zipfile.ZipFile(archive) as zipped:
            prefix = f"{REPO}.app/Contents/"
            info = plistlib.loads(zipped.read(prefix + "Info.plist"))
            if (info.get("CFBundleShortVersionString") != version
                    or info.get("CFBundleIdentifier") != "local.xpinperftest.monitor"
                    or info.get("CFBundleName") != REPO or info.get("CFBundleExecutable") != REPO):
                raise SystemExit("zip 中的应用版本、名称或标识不符")
            executable = zipped.extract(prefix + "MacOS/XPinPerfTest", tmp)
            subprocess.run(["/usr/bin/lipo", executable, "-verify_arch", arch], check=True)
    subprocess.run(["/usr/bin/hdiutil", "verify", dmg], check=True, stdout=subprocess.DEVNULL)
    return files


def attachments(release_id, access_token):
    status, items = api("GET", f"releases/{release_id}/attach_files?access_token={urllib.parse.quote(access_token)}")
    if status != 200 or not isinstance(items, list):
        raise SystemExit(f"无法读取现有附件 (HTTP {status})，已停止上传")
    return {item["name"]: item for item in items}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("version")
    parser.add_argument("notes", nargs="?", default="")
    parser.add_argument("--attach", action="store_true")
    parser.add_argument("--check", action="store_true", help="仅离线校验本地发布文件")
    parser.add_argument("--arch", choices=["arm64", "x86_64"], default=platform.machine())
    args = parser.parse_args()
    version = args.version.removeprefix("v")
    notes = args.notes
    files = release_files(version, args.arch) if args.attach or args.check else []
    if args.check:
        print("本地发布文件校验通过")
        return
    tag = f"v{version}"
    access_token = token()

    status, existing = api("GET", f"releases/tags/{tag}?access_token={urllib.parse.quote(access_token)}")
    release_id = None
    if status == 200 and isinstance(existing, dict) and existing.get("id"):
        release_id = existing["id"]
        print("release exists:", release_id, tag)
    elif status == 404 or (status == 200 and existing is None):
        # Gitee returns the JSON literal null for a pushed tag with no release.
        # Other malformed 200 responses must not trigger a write.
        payload = {
            "access_token": access_token,
            "tag_name": tag,
            "target_commitish": "main",
            "name": f"XPinPerfTest {version}",
            "body": notes or f"XPinPerfTest {version}",
            "prerelease": False,
        }
        status, created = api("POST", "releases", payload)
        if status not in (200, 201) or not isinstance(created, dict) or not created.get("id"):
            raise SystemExit(f"创建 Release 失败: {status} {created}")
        release_id = created["id"]
        print("created release:", release_id, tag)

    else:
        raise SystemExit(f"查询 Release 失败 (HTTP {status})，已停止发布")

    if files:
        existing = attachments(release_id, access_token)
        # A retry may only fill gaps. Do not delete or overwrite a live artifact.
        for path in files:
            if path.name in existing:
                url = existing[path.name].get("browser_download_url")
                if not url or urllib.parse.urlparse(url).scheme != "https":
                    raise SystemExit(f"无法核对线上附件: {path.name}")
                with urllib.request.urlopen(url, timeout=60) as response:
                    if response.read(path.stat().st_size + 1) != path.read_bytes():
                        raise SystemExit(f"同名线上附件内容不同，请发布新的版本: {path.name}")
        for path in files:
            if path.name in existing:
                continue
            result = upload(release_id, path, access_token)
            print("uploaded:", path.name, result.get("browser_download_url", ""))
        uploaded = attachments(release_id, access_token)
        if not all(path.name in uploaded for path in files):
            raise SystemExit("线上附件尚未齐全，请检查后重试")
    print(f"release url: https://gitee.com/{OWNER}/{REPO}/releases/tag/{tag}")


if __name__ == "__main__":
    main()
