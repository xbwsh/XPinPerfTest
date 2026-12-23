"""Optional macOS GUI test. All apps, test IDs and update files are temporary."""
import plistlib
import subprocess
import tempfile
import time
from pathlib import Path
from uuid import uuid4

BASE = Path(__file__).resolve().parents[1]
SWIFT = ["xcrun", "swiftc", "-swift-version", "5", "-module-cache-path", BASE / ".build/module-cache"]
DUMMY = r"""
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let info = Bundle.main.infoDictionary!
let marker = URL(fileURLWithPath: info["TestMarker"] as! String)
let lifetime = info["TestLifetime"] as! Double
DispatchQueue.main.async {
    try! Data().write(to: marker)
    DispatchQueue.main.asyncAfter(deadline: .now() + lifetime) { app.terminate(nil) }
}
app.run()
"""


def run(*args):
    subprocess.run(args, check=True, cwd=BASE, timeout=90)


def build_fixtures(root):
    identifier = "local.xpinperftest.test." + uuid4().hex
    # Use a unique identifier and root so no installed app or user update
    # directory can be used, even if a real update is already pending.
    source = (BASE / "Sources/XPinPerfTest/UpdateTransaction.swift").read_text()
    begin = source.index("    static let identifier")
    end = source.index("    static let failureLog")
    settings = (f'    static let identifier = "{identifier}"\n'
                f'    static let root = URL(fileURLWithPath: "{root}", isDirectory: true)\n')
    test_source = root / "UpdateTransaction.swift"
    test_source.write_text(source[:begin] + settings + source[end:])
    dummy = root / "Dummy.swift"
    dummy.write_text(DUMMY)
    run(*SWIFT, dummy, "-o", root / "Dummy")
    run(*SWIFT, "-parse-as-library", test_source, "Sources/XPinPerfTestUpdate/main.swift", "-o", root / "XPinPerfTestUpdate")
    run("codesign", "--force", "--sign", "-", root / "XPinPerfTestUpdate")
    return identifier


def bundle(root, path, identifier, version, marker, lifetime):
    contents = path / "Contents"
    for folder in ("Helpers", "MacOS"):
        (contents / folder).mkdir(parents=True)
    info = dict(CFBundleExecutable="Dummy", CFBundleIdentifier=identifier,
                CFBundlePackageType="APPL", CFBundleShortVersionString=version,
                CFBundleVersion=version, LSUIElement=True, LSMinimumSystemVersion="13.0",
                TestMarker=str(marker), TestLifetime=lifetime)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    run("ditto", root / "XPinPerfTestUpdate", contents / "Helpers/XPinPerfTestUpdate")
    run("ditto", root / "Dummy", contents / "MacOS/Dummy")
    run("codesign", "--force", "--sign", "-", path)


def check(root, identifier, fail):
    name = "rollback" if fail else "success"
    target = root / (name + ".app")
    work = root / name
    marker = root / (name + ".new")
    previous = root / (name + ".old")
    log = root / "last-update-error.txt"
    bundle(root, target, identifier, "1.0", previous, 0.4)
    bundle(root, work / "staging/XPinPerfTest.app", identifier, "1.1", marker, 0.15 if fail else 3.5)
    with subprocess.Popen(["/bin/sleep", "0.3"]) as parent:
        with subprocess.Popen([target / "Contents/Helpers/XPinPerfTestUpdate", str(parent.pid), target, work, "1.1"]) as helper:
            parent.wait(timeout=5)
            result = helper.wait(timeout=45)
    error = log.read_text() if log.exists() else ""
    version = plistlib.loads((target / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    assert result == 0 and marker.is_file(), f"new app never launched: {error}"
    assert version == ("1.0" if fail else "1.1"), f"unexpected {version}: {error}"
    assert bool(error) == fail and work.exists() == fail, "incorrect update cleanup"
    if fail:
        for _ in range(60):
            if previous.is_file():
                break
            time.sleep(0.05)
        assert previous.is_file(), "old app was not relaunched"
    run("codesign", "--verify", "--strict", target)
    time.sleep(0.8 if fail else 2)
    print("PASS:", name, version, flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="XPinSmoke-") as directory:
        root = Path(directory).resolve()
        identifier = build_fixtures(root)
        check(root, identifier, False)
        check(root, identifier, True)
