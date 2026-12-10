#!/usr/bin/env python3
"""Exercise a reviewed archive through Ext's persistent same-user peer transport."""
import argparse
import base64
import contextlib
import ctypes
from datetime import datetime, timedelta, timezone
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid
import zipfile

PACKAGE = "window_darwin"
CONTRACT = {"name": "ext.system.surface.session", "version": "v1"}
SERVE_ARGS = ["package", "serve", PACKAGE, "ext.system.surface.session@v1"]
PLUGIN_API = "ext.io.pc/v1"
ROOT = Path(__file__).resolve().parent.parent


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def wait_for(label, callback):
    end = time.monotonic() + 8
    while time.monotonic() < end:
        result = callback()
        if result:
            return result
        time.sleep(0.05)
    raise RuntimeError(f"timed out waiting for {label}")


def token():
    return uuid.uuid4().hex


def encode(value):
    return json.dumps(value, separators=(",", ":")).encode()


def run(executable, args, env, *, timeout=60, **kwargs):
    return subprocess.run([str(executable), *map(str, args)], env=env, timeout=timeout, check=True, **kwargs)


def peer_registrations(ext, env):
    path = env.get("EXT_LEDGER_LIBRARY")
    if not path and env.get("EXT_PLUGIN_LIBRARY"):
        beside_plugin = Path(env["EXT_PLUGIN_LIBRARY"]).parent / "libext_ledger.dylib"
        if beside_plugin.is_file():
            path = beside_plugin
    if not path:
        path = ext.parent / "ext-lib/libext_ledger.dylib"
    require(Path(path).is_file(), "set EXT_LEDGER_LIBRARY to the libext_ledger.dylib used by ext")
    ledger = ctypes.CDLL(str(path))
    u64, size, pointer = ctypes.c_uint64, ctypes.c_size_t, ctypes.c_void_p
    ledger.ext_ledger_open.argtypes = [ctypes.c_char_p, size, ctypes.POINTER(u64)]
    ledger.ext_ledger_call.argtypes = [u64, ctypes.c_char_p, ctypes.c_char_p, size,
                                     ctypes.POINTER(pointer), ctypes.POINTER(size)]
    ledger.ext_ledger_close.argtypes = [u64]
    ledger.ext_ledger_free.argtypes = [pointer]
    ledger.ext_ledger_free.restype = None
    handle = u64()
    config = encode({"object": "store", "backend": "reader", "path": env["EXT_LEDGER_PATH"]})
    status = ledger.ext_ledger_open(config, len(config), ctypes.byref(handle))
    require(status == 0, f"open peer ledger returned status {status}")
    try:
        rows, length = pointer(), size()
        status = ledger.ext_ledger_call(handle, b"peer_list", b"{}", 2,
                                        ctypes.byref(rows), ctypes.byref(length))
        require(status == 0, f"read peer ledger returned status {status}")
        try:
            return [row["attributes"]["registration"]
                    for row in json.loads(ctypes.string_at(rows, length.value))]
        finally:
            ledger.ext_ledger_free(rows)
    finally:
        ledger.ext_ledger_close(handle)


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=8)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


class Peer:
    def __init__(self, registration, identity):
        self.registration = registration
        self.session = registration["session"]["id"]
        self.descriptor = self.post("/descriptor", {})
        require(self.descriptor == registration["descriptor"], "peer descriptor changed")
        require(self.descriptor["identity"] == identity, "peer identity differs from reviewed package")
        require(len(self.descriptor["contracts"]) == 1, "unexpected peer contract count")
        contract = self.descriptor["contracts"][0]
        require(all(contract.get(key) == value for key, value in CONTRACT.items()), "unexpected peer contract")
        self.operations = {operation["name"]: operation for operation in contract["operations"]}

    def post(self, endpoint, payload):
        connection = UnixHTTP(self.registration["socket"])
        try:
            connection.request("POST", endpoint, body=encode(payload), headers={
                "Ext-Peer-Session": self.session, "Content-Type": "application/json",
            })
            response = connection.getresponse()
            data = response.read((24 << 20) + 1)
            require(len(data) <= 24 << 20, "peer response exceeds the Ext frame limit")
            require(response.status == 200, f"peer {endpoint} returned HTTP {response.status}: {data[:256]!r}")
            return json.loads(data)
        finally:
            connection.close()

    def call(self, operation, payload, error=None):
        request = {
            "apiVersion": PLUGIN_API,
            "id": token(),
            "plugin": self.descriptor["identity"],
            "contract": CONTRACT,
            "operation": operation,
            "deadline": (datetime.now(timezone.utc) + timedelta(seconds=5)).isoformat(),
            "payload": payload,
        }
        surface = self.operations[operation].get("surface")
        if surface:
            request["surface"] = surface
        response = self.post("/call", request)
        require(response.get("apiVersion") == PLUGIN_API and response.get("id") == request["id"],
                f"{operation} returned a mismatched Ext response")
        remote = response.get("error")
        if error:
            require(remote and remote["code"] == error, f"{operation} expected {error}, got {remote}")
        else:
            require(not remote and "payload" in response, f"{operation}: {remote}")
        return response.get("payload")


@contextlib.contextmanager
def serve(ext, env, identity, exclude=None):
    with tempfile.TemporaryFile() as log:
        process = subprocess.Popen([str(ext), *SERVE_ARGS], env=env, stdout=log, stderr=log)
        try:
            def ready():
                status = os.pread(log.fileno(), 1 << 20, 0).decode(errors="replace")
                require(process.poll() is None, f"Ext peer exited during startup: {status}")
                if f"serving {PACKAGE} " not in status:
                    return None
                matches = [row for row in peer_registrations(ext, env)
                           if row["descriptor"]["identity"] == identity and row["session"]["id"] != exclude]
                require(len(matches) <= 1, "multiple candidate peer sessions")
                return matches[0] if matches else None

            peer = Peer(wait_for("registered Ext peer", ready), identity)
            yield peer
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=3)
            status = os.pread(log.fileno(), 1 << 20, 0).decode(errors="replace")
            require(process.returncode == 0, f"Ext peer failed to clean up: {status}")


def read_state(directory):
    try:
        return json.loads((directory / "state.json").read_bytes())
    except FileNotFoundError:
        return None


def state_when(directory, label, predicate):
    def match():
        state = read_state(directory)
        return state if state and predicate(state) else None
    return wait_for(label, match)


def command(directory, operation, window="A", predicate=lambda state: True):
    identifier = token()
    staging = directory / "command.tmp"
    staging.write_bytes(encode({"id": identifier, "window": window, "operation": operation}))
    staging.replace(directory / "command.json")
    return state_when(directory, f"fixture {operation} {window}",
                      lambda state: state["command"] == identifier and predicate(state))


@contextlib.contextmanager
def fixture(work, env):
    directory = work / "fixture"
    directory.mkdir()
    app = work / "ExtWindowTest.app"
    macos = app / "Contents/MacOS"
    macos.mkdir(parents=True)
    binary = macos / "ExtWindowTest"
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleExecutable": binary.name, "CFBundleIdentifier": "app.xallet.window-darwin.fixture",
        "CFBundleName": binary.name, "CFBundlePackageType": "APPL",
        "NSPrincipalClass": "NSApplication",
    }))
    # A cold Swift module cache can take longer to compile under Rosetta.
    run("/usr/bin/xcrun", ["swiftc", "-module-cache-path", work / "swift-cache",
                          ROOT / "Tests/TwoWindowApp.swift", "-o", binary], env, timeout=180)
    signer = env.get("EXT_SIGN_IDENTITY", "-")
    timestamp = "--timestamp=none" if signer == "-" else "--timestamp"
    run("/usr/bin/codesign", ["--force", "--options", "runtime", "--sign", signer, timestamp, app], env)
    run("/usr/bin/codesign", ["--verify", "--strict", app], env)
    run("/usr/bin/open", ["-n", app, "--args", directory], env)
    try:
        state = state_when(directory, "the two signed fixture windows", lambda row: len(row["windows"]) == 2)
        yield directory, state
    finally:
        state = read_state(directory)
        if state:
            with contextlib.suppress(ProcessLookupError):
                os.kill(state["pid"], signal.SIGTERM)


def discover(peer, state):
    return peer.call("discover", {"pid": state["pid"], "limit": 16})["windows"]


def find_window(windows, state, name):
    bounds = state["windows"][name]["bounds"]
    matching = [window for window in windows if window["bounds"] == bounds and window["pid"] == state["pid"]]
    require(len(matching) == 1, f"expected one exact discovery match for window {name}")
    return matching[0]


def capture(peer, window):
    return peer.call("capture", {"window": window, "max_pixels": 1_500_000,
                                 "max_bytes": 3_000_000, "timeout_ms": 3000})


def input_window(peer, snapshot, event, error=None):
    return peer.call("input", {"window": snapshot["window"], "capture": snapshot["capture"],
                               "input": event, "max_text_runes": 64, "timeout_ms": 2000}, error)


def marker_click(directory, snapshot, expected_marker):
    geometry = snapshot["geometry"]
    image = snapshot["image"]
    png = base64.b64decode(image["data"], validate=True)
    require(image["format"] == "image/png" and png[:8] == b"\x89PNG\r\n\x1a\n", "capture has invalid PNG header")
    for index, dimension in enumerate(("width", "height")):
        pixel_length = geometry["pixel_" + dimension]
        header = int.from_bytes(png[16 + index * 4:20 + index * 4], "big")
        require(header == pixel_length == image[dimension], f"capture {dimension} disagrees with geometry")
    (directory / "capture.png").write_bytes(png)
    marker = command(directory, "sample").get("capturedMarker")
    require(marker, "capture did not contain the red marker")
    for dimension, axis in (("width", "x"), ("height", "y")):
        points_per_pixel = geometry["bounds"][dimension] / geometry["pixel_" + dimension]
        require(abs(marker[axis] * points_per_pixel - expected_marker[axis]) < 6,
                f"captured marker {axis} disagrees with the selected window")
    return {"kind": "pointer-click", "point": marker}


def observe(peer, window):
    return peer.call("ax-observe", {"window": window, "max_elements": 64, "max_depth": 12,
                                    "include_text": True, "timeout_ms": 2000})["elements"]


def ax_element(elements, identifier):
    matches = [element for element in elements if element["attributes"].get("AXIdentifier")
               == {"kind": "string", "value": identifier}]
    require(len(matches) == 1, f"expected one scoped Accessibility element {identifier}")
    return matches[0]["element"]


def pointer_gestures(peer, directory, snapshot):
    def point(x, y):
        geometry = snapshot["geometry"]
        dimensions = (("x", "width", x), ("y", "height", y))
        pixels = {axis: local * geometry[f"pixel_{size}"] // geometry["bounds"][size]
                  for axis, size, local in dimensions}
        expected = [pixels[axis] * geometry["bounds"][size] // geometry[f"pixel_{size}"]
                    for axis, size, _ in dimensions]
        return pixels, expected

    # Use bare content outside the field, button, and capture marker.
    move, _ = point(204, 67)
    start, start_point = point(205, 100)
    end, end_point = point(167, 120)
    scroll, scroll_point = point(120, 125)
    events = [
        {"kind": "pointer-scroll", "point": scroll, "delta_x": 7, "delta_y": -5},
        {"kind": "pointer-drag", "point": start, "end": end},
    ]
    focused = command(directory, "focus", predicate=lambda row: row["active"] and row["windows"]["A"]["key"])
    input_window(peer, snapshot, {"kind": "pointer-move", "point": move}, "unsupported")
    # Let AppKit process any queued input before checking both delivery counts.
    time.sleep(0.1)
    before = command(directory, "state")
    for name in ("A", "B"):
        require(before["windows"][name]["pointerCounts"].get("move", 0) ==
                focused["windows"][name]["pointerCounts"].get("move", 0),
                f"an unsupported move reached window {name}")
    print("focused pointer move reported unsupported without a native event")

    for event in events:
        input_window(peer, snapshot, event)
    before_counts = before["windows"]["A"]["pointerCounts"]
    expected = {"down": start_point, "drag": end_point, "up": end_point, "scroll": scroll_point}
    try:
        after = state_when(directory, "native scroll and completed drag",
                           lambda row: row["windows"]["A"]["pointerCounts"].get("up", 0) > before_counts.get("up", 0))
    except RuntimeError as error:
        raise RuntimeError(f"{error}: {read_state(directory)}") from error
    a, b = (after["windows"][name] for name in ("A", "B"))
    require(a["scrollDelta"] == [7, -5], f"selected window received an incorrect scroll delta: {a['scrollDelta']}")
    for kind, location in expected.items():
        require(a["pointerCounts"].get(kind, 0) == before_counts.get(kind, 0) + 1
                and a["pointerPoints"].get(kind) == location,
                f"selected window did not receive exactly one {kind} at {location}")
        require(b["pointerCounts"].get(kind, 0) == before["windows"]["B"]["pointerCounts"].get(kind, 0),
                f"control window received {kind}")

    focused = command(directory, "focus", "B", lambda row: row["active"] and row["windows"]["B"]["key"])
    denied_move, denied_point = point(211, 78)
    for event in [{"kind": "pointer-move", "point": denied_move}, *events]:
        input_window(peer, snapshot, event, "not_focused")
    checked = command(directory, "state")
    for name in ("A", "B"):
        after_denial = checked["windows"][name]
        require(after_denial["movePoints"].count(denied_point) == focused["windows"][name]["movePoints"].count(denied_point),
                "a denied move reached the fixture")
        require(all(after_denial["pointerCounts"].get(kind, 0) == focused["windows"][name]["pointerCounts"].get(kind, 0)
                    for kind in expected), "a denied gesture reached the fixture")
    print("native drag and scroll reached only the focused selected window at capture-local coordinates")
    return checked


def live(ext, env, identity, directory, initial, peer):
    initial = command(directory, "focus", predicate=lambda row: row["active"] and row["windows"]["A"]["key"])
    prior = find_window(discover(peer, initial), initial, "A")["window"]
    windows = discover(peer, initial)
    peer.call("bind", {"window": prior}, "stale")
    target = find_window(windows, initial, "A")
    control = find_window(windows, initial, "B")
    require(target["window"] != control["window"] and target["id"] != control["id"], "windows share an identity")
    window = peer.call("bind", {"window": target["window"]})["window"]
    description = peer.call("describe", {"window": window})
    require(description["id"] == target["id"] and description["bounds"] == target["bounds"],
            "binding changed the selected window")
    features = description["features"]
    require(all(features[name] == "available" for name in ("capture", "pointer", "accessibility")),
            f"native acceptance requires granted capture, pointer, and Accessibility: {features}")
    require(features["keyboard"] == "unsupported", "unsafe keyboard delivery advertised as available")
    peer.call("capture", {"window": window, "max_pixels": 1,
                          "max_bytes": 3_000_000, "timeout_ms": 3000}, "limit")
    snapshot = capture(peer, window)
    click = marker_click(directory, snapshot, initial["windows"]["A"]["marker"])
    input_window(peer, snapshot, click)
    state_when(directory, "native pointer hit on the selected window",
               lambda row: row["windows"]["A"]["hits"] == 1)

    input_window(peer, snapshot, {"kind": "keyboard-text", "text": "Unsafe delivery"}, "unsupported")
    command(directory, "focus", "B", lambda row: row["active"] and row["windows"]["B"]["key"])
    input_window(peer, snapshot, click, "not_focused")
    input_window(peer, snapshot, {"kind": "keyboard-key", "key": "space"}, "unsupported")

    elements = observe(peer, window)
    require(all(e["attributes"].get("AXIdentifier", {}).get("value") not in
                {"fixture.button.B", "fixture.field.B"} for e in elements), "control window elements were exposed")
    field = {"window": window, "element": ax_element(elements, "fixture.field.A"), "attribute": "AXValue"}
    button = {"window": window, "element": ax_element(elements, "fixture.button.A"), "action": "AXPress"}
    expected = {"kind": "string", "value": "AX write to A"}
    peer.call("ax-set", {**field, "value": expected})
    require(peer.call("ax-read", field)["value"] == expected, "AX write did not reach the selected element")
    peer.call("ax-perform", button)
    state_when(directory, "native Accessibility press",
               lambda row: row["windows"]["A"]["presses"] == 1)
    command(directory, "replace")
    peer.call("ax-perform", button, "stale")
    replacement = ax_element(observe(peer, window), "fixture.button.A")
    peer.call("ax-perform", {**button, "element": replacement})
    state_when(directory, "replacement Accessibility button press",
               lambda row: row["windows"]["A"]["presses"] == 2)

    command(directory, "focus", predicate=lambda row: row["active"] and row["windows"]["A"]["key"])
    moved = command(directory, "move", predicate=lambda row: row["windows"]["A"]["bounds"] != target["bounds"])
    input_window(peer, snapshot, click, "stale")
    moved_capture = capture(peer, window)
    moved_click = marker_click(directory, moved_capture, moved["windows"]["A"]["marker"])
    input_window(peer, moved_capture, moved_click)
    state = state_when(directory, "native pointer hit after recapture",
                       lambda row: row["windows"]["A"]["hits"] == 2)
    control_before = initial["windows"]["B"]
    require(all(state["windows"]["B"][key] == control_before[key]
                for key in ("downs", "hits", "presses", "keys", "text")), "control window received an operation")
    require(state["windows"]["A"]["downs"] == 2, "a rejected pointer operation still reached the target")
    require(state["windows"]["A"]["keys"] == initial["windows"]["A"]["keys"],
            "a rejected keyboard operation still reached the target")

    state = pointer_gestures(peer, directory, moved_capture)
    first_button = ax_element(observe(peer, window), "fixture.button.A")
    with serve(ext, env, identity, exclude=peer.session) as second:
        second.call("describe", {"window": window}, "stale")
        second_target = find_window(discover(second, state), state, "A")
        require(second_target["id"] == target["id"], "the second session discovered a different native window")
        second_window = second_target["window"]
        require(second_window != window, "session reused a window handle")
        second_bound = second.call("bind", {"window": second_window})
        require(second_bound["window"] == second_window and second_bound["id"] == target["id"],
                "the second session did not bind that exact window")

        # The second session has its own current receipt and AX snapshot for
        # the same native window. Only the supplied child handle is foreign.
        second_capture = capture(second, second_window)
        require(second_capture["capture"] != moved_capture["capture"], "session reused a capture handle")
        foreign_capture = {"window": second_window, "capture": moved_capture["capture"]}
        input_window(second, foreign_capture, moved_click, "stale")

        second_button = ax_element(observe(second, second_window), "fixture.button.A")
        require(second_button != first_button, "session reused an Accessibility handle")
        second.call("ax-perform", {"window": second_window, "element": first_button, "action": "AXPress"}, "stale")
        print("cross-session window, capture and Accessibility handles were rejected")

        original_a = state["windows"]["A"]
        replaced = command(directory, "replace-window",
                           predicate=lambda row: "A" in row["windows"] and row["active"] and row["windows"]["A"]["key"] and
                           row["windows"]["A"]["bounds"] == original_a["bounds"] and
                           row["windows"]["A"]["windowNumber"] != original_a["windowNumber"])
        require(replaced["pid"] == initial["pid"], "replacement window changed the process")
        require(replaced["windows"]["B"]["windowNumber"] == state["windows"]["B"]["windowNumber"],
                "replacement changed the control window")
        input_window(second, second_capture, moved_click, "stale")
        second.call("describe", {"window": second_window}, "stale")

    peer.call("ax-perform", {"window": window, "element": first_button, "action": "AXPress"}, "stale")
    peer.call("describe", {"window": window}, "stale")
    peer.call("capture", {"window": window, "max_pixels": 1_500_000,
                          "max_bytes": 3_000_000, "timeout_ms": 3000}, "stale")

    with serve(ext, env, identity, exclude=peer.session) as fresh:
        found = discover(fresh, replaced)
        require(all(window["id"] != target["id"] for window in found), "original window remained discoverable")
        replacement_target = find_window(found, replaced, "A")
        fresh_window = fresh.call("bind", {"window": replacement_target["window"]})["window"]
        require(fresh.call("describe", {"window": fresh_window})["id"] == replacement_target["id"],
                "new session did not retain the replacement identity")
        new_capture = capture(fresh, fresh_window)
        new_click = marker_click(directory, new_capture, replaced["windows"]["A"]["marker"])
        command(directory, "focus", predicate=lambda row: row["active"] and row["windows"]["A"]["key"])
        input_window(fresh, new_capture, new_click)
        final = state_when(directory, "fresh click on the replacement window", lambda row: row["windows"]["A"]["hits"] == 1)
        require(final["windows"]["A"]["presses"] == 0 and final["windows"]["A"]["downs"] == 1,
                "the replacement received a stale action")
        require(all(final["windows"]["B"][key] == state["windows"]["B"][key] for key in ("downs", "hits", "presses", "keys", "text")),
                "the control window received an operation during replacement")
        fresh.call("close", {"window": fresh_window})
        fresh.call("describe", {"window": fresh_window}, "stale")
    print("replacing A at identical bounds invalidated its old handles and required a fresh attachment")
    os.kill(initial["pid"], 0)
    state = read_state(directory)
    require(state["pid"] == initial["pid"] and set(state["windows"]) == {"A", "B"},
            "closing the session stopped the fixture or closed one of its windows")

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("sha256", help="expected SHA-256 from the reviewed registry index")
    parser.add_argument("--smoke", action="store_true", help="check signing, package trust and transport without native grants")
    args = parser.parse_args()
    require(sys.platform == "darwin", "macOS is required")
    executable = shutil.which(os.environ.get("EXT", "ext"))
    require(executable, "set EXT to the ext executable or add it to PATH")
    ext = Path(executable).resolve()
    archive = args.archive.resolve(strict=True)
    digest = hashlib.sha256()
    with archive.open("rb") as data:
        for chunk in iter(lambda: data.read(1 << 20), b""):
            digest.update(chunk)
    require(digest.hexdigest() == args.sha256, "archive SHA-256 differs from the reviewed digest")
    # Darwin's Unix domain socket paths must fit within 104 bytes.
    with tempfile.TemporaryDirectory(prefix="ext-window-test.", dir="/tmp") as temp:
        work = Path(temp).resolve()
        env = {**os.environ, "EXT_HOME": str(work / "home"), "EXT_LEDGER_PATH": str(work / "ledger"),
               "TMPDIR": str(work)}
        with zipfile.ZipFile(archive) as package:
            executable_copy = work / "ExtWindowDarwin"
            executable_copy.write_bytes(package.read("provider"))
            executable_copy.chmod(0o755)
        run("/usr/bin/codesign", ["--verify", "--strict", executable_copy], env)
        run(ext, ["package", "install", archive, "--sha256", args.sha256], env)
        refusal = subprocess.run([str(ext), *SERVE_ARGS], env=env,
                                 capture_output=True, text=True, timeout=10)
        require(refusal.returncode != 0 and "trust" in refusal.stderr.lower(),
                f"Ext did not deny the untrusted package: {refusal.stderr}")
        manifest = json.loads(run(ext, ["package", "inspect", PACKAGE], env, stdout=subprocess.PIPE).stdout)
        identity = manifest["identity"]
        run(ext, ["package", "trust", PACKAGE], env)
        run(ext, ["package", "verify", PACKAGE], env)
        fixture_scope = contextlib.nullcontext() if args.smoke else fixture(work, env)
        with fixture_scope as running:
            with serve(ext, env, identity) as peer:
                peer.call("describe", {"window": str(uuid.uuid4())}, "stale")
                if running:
                    live(ext, env, identity, *running, peer)
            require(not peer_registrations(ext, env), "Ext did not withdraw its registration during cleanup")
            if running:
                directory, initial = running
                os.kill(initial["pid"], 0)
                require(read_state(directory)["pid"] == initial["pid"], "disconnect stopped the fixture")
                print("native delivery, isolation, stale handles and target survival after disconnect passed")
        print(f"{PACKAGE} {identity['version']} {args.sha256} passed"
              + (" signed packaging and transport smoke" if args.smoke else " signed native acceptance"))


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"window_darwin acceptance: {error}")
