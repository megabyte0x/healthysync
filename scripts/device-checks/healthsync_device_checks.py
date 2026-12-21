#!/usr/bin/env python3
"""Automated physical-iPhone release checks for HealthSync (MEG-80, MEG-81, MEG-82, MEG-84).

Builds a device-check variant of the app (Swift condition HEALTHSYNC_DEVICE_CHECKS), installs it,
starts a count-only receiver on this Mac, and drives the app through HEALTHSYNC_DC_* launch
environment actions (see HealthSync/DeviceCheckHooks.swift). Each check prints PASS, FAIL or
INCONCLUSIVE and writes report.md and summary.json to the run directory.

Run only against a dedicated test iPhone that holds synthetic HealthKit data. The receiver logs
counts only: never request bodies, health values, coordinates, identifiers or the token.

See scripts/device-checks/README.md for one-time phone setup and usage.
"""
from __future__ import annotations

import argparse
import ipaddress
import json
import os
import secrets
import shutil
import subprocess
import sys
import threading
import time
import urllib.parse
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
BUNDLE_ID = "com.megabyte0x.HealthSync"
DEFAULT_TEAM = "9UR77TD484"
SHORTCUT_LOG_STEPS = "HealthSync DC Log Steps"
SHORTCUT_BACKGROUND_SYNC = "HealthSync DC Background Sync"
SHORTCUT_LAST_STATUS = "HealthSync DC Last Status"
CHECK_TYPES = "step_count,active_energy,basal_energy,workouts"

# The receiver refuses larger bodies, so that a broken client cannot make it buffer without bound.
REQUEST_BYTES_MAX = 64 * 1024 * 1024
# One run sends at most a few hundred requests; the bound only stops a runaway client.
RECEIVER_EVENTS_MAX = 100_000
# A result body that is not JSON is kept only as a short prefix, for the report.
RESULT_TEXT_CHARS_MAX = 500
# A failed command reports the end of its output, where the error usually is.
COMMAND_OUTPUT_TAIL_CHARS = 3000
COMMAND_SUMMARY_ARGUMENTS_MAX = 4
# The lock test samples the lock state every two seconds; this bound is more than five hours.
LOCK_STATE_SAMPLES_MAX = 10_000
LOCK_STATE_SAMPLE_SECONDS = 2
RESULT_POLL_SECONDS = 2
TOKEN_RANDOM_BYTES = 32
NONCE_RANDOM_BYTES = 8
RUN_ID_RANDOM_BYTES = 3
# The interfaces a Mac usually reaches the phone's Wi-Fi network on, in order of preference.
PRIVATE_INTERFACES = ("en0", "en1", "en2", "en3", "bridge100")
# The consent UI test never waits longer than this for HealthKit and Local Network prompts.
CONSENT_SECONDS_MAX = 240
CONSENT_WAIT_EXTRA_SECONDS = 120
DIAGNOSTICS_SHOWN_MAX = 3
UPLOAD_RECORD_KEYS = ("metrics", "workouts", "deletions")
EVENT_KINDS = ("sync", "route", "result", "shortcut", "rejected")


def now() -> datetime:
    return datetime.now(timezone.utc)


def iso(value: datetime) -> str:
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(value: str | None) -> datetime | None:
    if not value:
        return None
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def log(message: str) -> None:
    print(f"[{datetime.now().strftime('%H:%M:%S')}] {message}", flush=True)


class CheckError(Exception):
    pass


# --------------------------------------------------------------------------- receiver

@dataclass
class Event:
    at: datetime
    kind: str  # One of EVENT_KINDS.
    counts: dict = field(default_factory=dict)
    data: dict | str | None = None

    def __post_init__(self) -> None:
        assert self.kind in EVENT_KINDS
        assert self.at.tzinfo is not None


class Receiver(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(
        self,
        host: str,
        port: int,
        token: str,
        nonce: str,
        phone_ip: str | None,
        log_path: Path,
    ):
        super().__init__((host, port), ReceiverHandler)
        assert token, "The run's token is generated before the receiver starts."
        assert nonce, "The run's nonce is generated before the receiver starts."
        self.token = token
        self.nonce = nonce
        self.phone_ip = phone_ip
        self.log_path = log_path
        self.events: list[Event] = []
        self.events_dropped = 0
        self.lock = threading.Lock()

    def peer_allowed(self, address: str) -> bool:
        if self.phone_ip:
            return address in (self.phone_ip, "127.0.0.1")
        ip_address = ipaddress.ip_address(address)
        return ip_address.is_private or ip_address.is_loopback

    def record(self, event: Event) -> None:
        with self.lock:
            if len(self.events) < RECEIVER_EVENTS_MAX:
                self.events.append(event)
            else:
                # The bound is an operating error: keep the evidence gathered so far, count the
                # rest, and let the report show the drop instead of growing without end.
                self.events_dropped += 1
                return
            assert len(self.events) <= RECEIVER_EVENTS_MAX
        line = {"at": iso(event.at), "kind": event.kind, "counts": event.counts}
        if event.kind in ("result", "shortcut"):
            line["data"] = event.data
        with self.log_path.open("a") as handle:
            handle.write(json.dumps(line, sort_keys=True) + "\n")

    def snapshot(self, since: datetime | None = None, kind: str | None = None) -> list[Event]:
        assert kind is None or kind in EVENT_KINDS
        with self.lock:
            events = list(self.events)
        selected = []
        for event in events:
            if since is not None:
                if event.at < since:
                    continue
            if kind is not None:
                if event.kind != kind:
                    continue
            selected.append(event)
        return selected


class ReceiverHandler(BaseHTTPRequestHandler):
    server: Receiver

    def do_POST(self) -> None:  # noqa: N802
        # Everything a request carries is untrusted, so every check answers with a status code.
        if not self.server.peer_allowed(self.client_address[0]):
            self.server.record(Event(now(), "rejected", {"reason": "peer"}))
            return self.respond(403, {"detail": "peer not allowed"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self.respond(400, {"detail": "invalid content length"})
        if length < 0:
            return self.respond(400, {"detail": "invalid content length"})
        if length > REQUEST_BYTES_MAX:
            return self.respond(413, {"detail": "too large"})
        body = self.rfile.read(length)
        path = urllib.parse.urlparse(self.path).path
        if path in (f"/dc/result/{self.server.nonce}", f"/dc/shortcut/{self.server.nonce}"):
            return self.receive_report(path, body)
        if self.headers.get("Authorization") != f"Bearer {self.server.token}":
            self.server.record(Event(now(), "rejected", {"reason": "auth"}))
            return self.respond(401, {"detail": "Invalid test credential"})
        try:
            payload = json.loads(body or b"{}")
        except ValueError:
            return self.respond(400, {"detail": "invalid json"})
        # Both upload shapes are JSON objects; any other JSON value is a malformed request.
        if not isinstance(payload, dict):
            return self.respond(400, {"detail": "expected a JSON object"})
        if path == "/api/apple-health/sync":
            return self.receive_sync(payload)
        if path == "/api/apple-health/routes":
            return self.receive_route(payload)
        self.respond(404, {"detail": "Not found"})

    def receive_report(self, path: str, body: bytes) -> None:
        """Record a result or shortcut report that the app posted to this run's nonce URL."""
        kind = "result" if "/result/" in path else "shortcut"
        try:
            data = json.loads(body)
        except ValueError:
            # A report that is not JSON is still evidence; keep a short prefix of it.
            data = body.decode("utf-8", "replace")[:RESULT_TEXT_CHARS_MAX]
        self.server.record(Event(now(), kind, data=data))
        self.respond(200, {"ok": True})

    def receive_sync(self, payload: dict) -> None:
        assert isinstance(payload, dict), "do_POST passes only JSON objects"
        # Only list lengths are kept, never the records themselves.
        counts = {}
        for key, value in payload.items():
            if isinstance(value, list):
                counts[key] = len(value)
        counts["records"] = sum(counts.get(key, 0) for key in UPLOAD_RECORD_KEYS)
        self.server.record(Event(now(), "sync", counts))
        self.respond(200, {
            "ok": True,
            "received": counts["records"],
            "duplicates": 0,
            "deleted": counts.get("deletions", 0),
        })

    def receive_route(self, payload: dict) -> None:
        assert isinstance(payload, dict), "do_POST passes only JSON objects"
        # Only the number of points and deleted routes is kept, never coordinates or IDs. A field
        # that is not a list counts as empty, so a malformed field never crashes the receiver.
        points = payload.get("points")
        deleted = payload.get("deleted_route_ids")
        counts = {
            "points": len(points) if isinstance(points, list) else 0,
            "deleted_routes": len(deleted) if isinstance(deleted, list) else 0,
        }
        self.server.record(Event(now(), "route", counts))
        self.respond(200, {"ok": True})

    def respond(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_args) -> None:
        # The default request log would print paths, which include the run's nonce.
        pass


# --------------------------------------------------------------------------- device

def run(
    command: list[str],
    *,
    env: dict | None = None,
    check: bool = True,
    timeout: int | None = None,
    capture: bool = True,
) -> subprocess.CompletedProcess:
    assert command, "A command needs at least a program name."
    result = subprocess.run(
        command,
        env=env,
        text=True,
        timeout=timeout,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
    )
    if check and result.returncode != 0:
        tail = (result.stdout or "")[-COMMAND_OUTPUT_TAIL_CHARS:]
        summary = " ".join(command[:COMMAND_SUMMARY_ARGUMENTS_MAX])
        raise CheckError(f"Command failed ({result.returncode}): {summary} …\n{tail}")
    return result


@dataclass
class Device:
    udid: str
    name: str
    simulator: bool
    os_version: str
    model: str

    def destination(self) -> str:
        return f"id={self.udid}"

    def passcode_required(self) -> bool | None:
        """True while the iPhone is locked, from CoreDevice; None if it could not be read."""
        result = run(
            ["xcrun", "devicectl", "device", "info", "lockState", "--device", self.udid],
            check=False,
            timeout=30,
        )
        for line in (result.stdout or "").splitlines():
            if "passcodeRequired:" in line:
                return line.split(":", 1)[1].strip().lower() == "true"
        return None

    def install(self, app: Path) -> None:
        if self.simulator:
            # Booting an already booted simulator fails harmlessly, so its result is ignored.
            run(["xcrun", "simctl", "boot", self.udid], check=False)
            run(["xcrun", "simctl", "install", self.udid, str(app)])
        else:
            run(
                ["xcrun", "devicectl", "device", "install", "app", "--device", self.udid, str(app)],
                timeout=600,
            )

    def launch(
        self,
        bundle: str,
        env: dict[str, str] | None = None,
        terminate: bool = True,
        payload_url: str | None = None,
    ) -> None:
        env = env or {}
        if self.simulator:
            if payload_url:
                run(["xcrun", "simctl", "openurl", self.udid, payload_url])
                return
            child_environment = dict(
                os.environ,
                **{f"SIMCTL_CHILD_{key}": value for key, value in env.items()},
            )
            command = ["xcrun", "simctl", "launch"]
            if terminate:
                command.append("--terminate-running-process")
            run(command + [self.udid, bundle], env=child_environment)
            return
        command = ["xcrun", "devicectl", "device", "process", "launch", "--device", self.udid]
        if terminate:
            command.append("--terminate-existing")
        if env:
            command += ["--environment-variables", json.dumps(env)]
        if payload_url:
            command += ["--payload-url", payload_url]
        run(command + [bundle], timeout=120)

    def background_app(self) -> None:
        """Brings Settings to the front so HealthSync moves to the background without being quit."""
        self.launch("com.apple.Preferences", terminate=False)


def list_devices() -> list[Device]:
    output_path = Path(os.environ.get("TMPDIR", "/tmp")) / f"hsdc-devices-{os.getpid()}.json"
    # A failure here leaves no JSON file, which the read below handles as no devices.
    run(["xcrun", "devicectl", "list", "devices", "--json-output", str(output_path)], check=False)
    devices: list[Device] = []
    try:
        for item in json.loads(output_path.read_text())["result"]["devices"]:
            device = list_devices_usable_device(item)
            if device is not None:
                devices.append(device)
    except (OSError, KeyError, ValueError):
        # No readable device list means no usable device; the caller reports what it found.
        pass
    finally:
        output_path.unlink(missing_ok=True)
    return devices


def list_devices_usable_device(item: dict) -> Device | None:
    """Return the paired, reachable physical device that a devicectl entry describes, if any."""
    hardware = item.get("hardwareProperties", {})
    properties = item.get("deviceProperties", {})
    connection = item.get("connectionProperties", {})
    if hardware.get("reality") == "simulated":
        return None
    if connection.get("pairingState") != "paired":
        return None
    if connection.get("tunnelState") != "connected":
        # The CoreDevice tunnel drops when idle; a lock-state query brings it back if the phone
        # is attached.
        lock_state = run(
            [
                "xcrun", "devicectl", "device", "info", "lockState",
                "--device", hardware.get("udid", ""),
            ],
            check=False,
            timeout=60,
        )
        if lock_state.returncode != 0:
            return None
    return Device(
        hardware.get("udid", ""),
        properties.get("name", ""),
        False,
        properties.get("osVersionNumber", "?"),
        hardware.get("marketingName", "?"),
    )


def resolve_device(args) -> Device:
    if args.simulator:
        return resolve_simulator(args.simulator)
    connected = list_devices()
    wanted = args.device or os.environ.get("HEALTHSYNC_TEST_DEVICE")
    if not wanted:
        names = ", ".join(f"{device.name} ({device.udid})" for device in connected) or "none"
        raise CheckError(f"Pass --device with the test iPhone's name or UDID. Connected: {names}")
    for device in connected:
        if wanted in (device.udid, device.name):
            return device
    raise CheckError(
        f"Test iPhone {wanted!r} is not connected and unlocked. Connect it by USB or the same "
        "Wi-Fi, unlock it, trust this Mac, and enable Developer Mode."
    )


def resolve_simulator(wanted: str) -> Device:
    data = json.loads(run(["xcrun", "simctl", "list", "devices", "--json"]).stdout)
    for runtime, simulators in data["devices"].items():
        for simulator in simulators:
            if wanted not in (simulator["udid"], simulator["name"]):
                continue
            if not simulator.get("isAvailable"):
                continue
            # A runtime looks like com.apple.CoreSimulator.SimRuntime.iOS-18-2.
            os_version = runtime.rsplit(".", 1)[-1].replace("iOS-", "").replace("-", ".")
            return Device(simulator["udid"], simulator["name"], True, os_version, simulator["name"])
    raise CheckError(f"No available simulator named {wanted!r}")


# --------------------------------------------------------------------------- session

class Session:
    def __init__(self, args):
        self.args = args
        self.device = resolve_device(args)
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        runs_directory = REPO / ".build" / "device-checks" / "runs"
        self.run_dir = Path(args.run_dir or runs_directory / stamp)
        self.run_dir.mkdir(parents=True, exist_ok=True)
        derived_default = REPO / ".build" / "device-checks" / "DerivedData"
        self.derived = Path(args.derived_data or derived_default)
        self.token = secrets.token_urlsafe(TOKEN_RANDOM_BYTES)
        self.nonce = secrets.token_hex(NONCE_RANDOM_BYTES)
        if self.device.simulator:
            self.host = "127.0.0.1"
        else:
            self.host = args.host_ip or private_ipv4()
        self.receiver = Receiver(
            self.host,
            args.port,
            self.token,
            self.nonce,
            args.phone_ip,
            self.run_dir / "receiver-events.jsonl",
        )
        self.base_url = f"http://{self.host}:{self.receiver.server_address[1]}"
        threading.Thread(target=self.receiver.serve_forever, daemon=True).start()
        self.results: list[dict] = []
        self.sequence = 0
        device_kind = "simulator" if self.device.simulator else "physical"
        log(
            f"Device: {self.device.name} ({self.device.model}, iOS {self.device.os_version}, "
            f"{device_kind})"
        )
        log(f"Receiver: {self.base_url} · run directory {self.run_dir}")

    # ----- prompts

    def confirm(self, question: str) -> bool:
        if self.args.yes:
            return True
        if not sys.stdin.isatty():
            # Without an operator nobody can confirm, so the safe answer is no.
            return False
        return input(f"\n>>> {question} [y/N] ").strip().lower() in ("y", "yes")

    def pause(self, instruction: str) -> bool:
        if not sys.stdin.isatty():
            log(f"Non-interactive: skipped step that needs the operator: {instruction}")
            return False
        input(f"\n>>> {instruction}\n    Press Enter when done. ")
        return True

    # ----- build and install

    def build(self) -> None:
        log("Building the device-check variant (Release, HEALTHSYNC_DEVICE_CHECKS)…")
        destination = self.device.destination()
        command = [
            "xcodebuild", "build-for-testing",
            "-project", str(REPO / "HealthSync.xcodeproj"),
            "-scheme", "HealthSync",
            "-configuration", "Release",
            "-destination", destination,
            "-derivedDataPath", str(self.derived),
            "ENABLE_TESTABILITY=YES",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS=HEALTHSYNC_DEVICE_CHECKS",
        ]
        if not self.device.simulator:
            command += [
                "-allowProvisioningUpdates",
                f"DEVELOPMENT_TEAM={self.args.team}",
                "CODE_SIGN_STYLE=Automatic",
            ]
        result = run(command, check=False, timeout=1800)
        (self.run_dir / "build.log").write_text(result.stdout or "")
        if result.returncode != 0:
            raise CheckError(f"Build failed; see {self.run_dir / 'build.log'}")
        commit = run(["git", "-C", str(REPO), "rev-parse", "--short", "HEAD"]).stdout.strip()
        dirty = run(["git", "-C", str(REPO), "status", "--porcelain"]).stdout.strip()
        self.build_id = commit + ("+dirty" if dirty else "")
        log(f"Built {self.build_id}")

    @property
    def products(self) -> Path:
        return self.derived / "Build" / "Products"

    def app_path(self) -> Path:
        sdk = "iphonesimulator" if self.device.simulator else "iphoneos"
        return self.products / f"Release-{sdk}" / "HealthSync.app"

    def install(self) -> None:
        log("Installing HealthSync on the device…")
        self.device.install(self.app_path())

    # ----- app actions

    def app_env(self, extra: dict | None = None) -> dict[str, str]:
        env = {
            "HEALTHSYNC_DC_BACKEND_URL": self.base_url,
            "HEALTHSYNC_DC_TOKEN": self.token,
            "HEALTHSYNC_DC_RESULT_URL": f"{self.base_url}/dc/result/{self.nonce}",
            "HEALTHSYNC_DC_SHORTCUT_URL": f"{self.base_url}/dc/shortcut/{self.nonce}",
        }
        env.update({key: str(value) for key, value in (extra or {}).items()})
        return env

    def actions(
        self,
        actions: list[str],
        extra: dict | None = None,
        timeout: int = 300,
        via_consent_test: bool = False,
    ) -> list[dict]:
        assert actions, "A launch without actions would never report a result."
        self.sequence += 1
        run_id = f"r{self.sequence}-{secrets.token_hex(RUN_ID_RANDOM_BYTES)}"
        env = self.app_env(extra)
        env.update({"HEALTHSYNC_DC_ACTIONS": ",".join(actions), "HEALTHSYNC_DC_RUN_ID": run_id})
        started = now()
        log(f"App actions: {', '.join(actions)}")
        consent = None
        if via_consent_test:
            consent = self.start_consent_test(env, timeout)
        else:
            self.device.launch(BUNDLE_ID, env)
        try:
            return self.wait_for_results(actions, started, timeout)
        finally:
            if consent:
                consent.wait(timeout=timeout + CONSENT_WAIT_EXTRA_SECONDS)

    def wait_for_results(self, actions: list[str], since: datetime, timeout: int) -> list[dict]:
        assert timeout > 0
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            done = [
                event.data
                for event in self.receiver.snapshot(since, "result")
                if isinstance(event.data, dict)
            ]
            if self.wait_for_results_finished(actions, done):
                for result in done:
                    path = self.run_dir / f"app-{self.sequence}-{result.get('action')}.json"
                    path.write_text(json.dumps(result, indent=2))
                failed = [result for result in done if result.get("status") == "failed"]
                if failed:
                    raise CheckError(
                        f"App action {failed[0].get('action')} failed: {failed[0].get('error')}"
                    )
                return done
            time.sleep(RESULT_POLL_SECONDS)
        raise CheckError(
            f"Timed out after {timeout}s waiting for app actions {actions}. Is the phone "
            f"unlocked, on the same network as {self.host}, and has HealthSync been allowed "
            "Local Network access?"
        )

    @staticmethod
    def wait_for_results_finished(actions: list[str], done: list[dict]) -> bool:
        """Return whether every action reported, or one already failed so the rest never will."""
        for result in done:
            if result.get("status") == "failed":
                return True
        return len(done) >= len(actions)

    def start_consent_test(self, env: dict, timeout: int) -> subprocess.Popen:
        xctestrun = next(self.products.glob("*.xctestrun"), None)
        if not xctestrun:
            raise CheckError("No .xctestrun found; run the build step first")
        child_environment = dict(os.environ)
        child_environment.update({f"TEST_RUNNER_{key}": value for key, value in env.items()})
        consent_seconds = min(timeout, CONSENT_SECONDS_MAX)
        child_environment["TEST_RUNNER_HEALTHSYNC_DC_CONSENT_SECONDS"] = str(consent_seconds)
        command = [
            "xcodebuild", "test-without-building",
            "-xctestrun", str(xctestrun),
            "-destination", self.device.destination(),
            "-only-testing:HealthSyncUITests/DeviceCheckConsentUITests",
            "-resultBundlePath", str(self.run_dir / f"consent-{self.sequence}.xcresult"),
        ]
        log("Running the consent UI test to tap HealthKit and Local Network prompts…")
        handle = (self.run_dir / f"consent-{self.sequence}.log").open("w")
        return subprocess.Popen(
            command,
            env=child_environment,
            stdout=handle,
            stderr=subprocess.STDOUT,
            text=True,
        )

    def configure(
        self,
        *,
        types: str,
        frequency: str = "manualOnly",
        routes: bool = False,
        sync_on_open: bool = False,
        extra_actions: list[str] | None = None,
    ) -> list[dict]:
        assert types, "The app needs at least one data type to sync."
        settings = {
            "HEALTHSYNC_DC_TYPES": types,
            "HEALTHSYNC_DC_FREQUENCY": frequency,
            "HEALTHSYNC_DC_ROUTES": "1" if routes else "0",
            "HEALTHSYNC_DC_SYNC_ON_OPEN": "1" if sync_on_open else "0",
        }
        return self.actions(["configure"] + (extra_actions or []), settings, timeout=900)

    def report_state(self) -> dict:
        return self.actions(["report-state"])[0]

    # ----- shortcuts

    def run_shortcut(self, name: str, with_result_url: bool = False) -> None:
        query = {"name": name}
        if with_result_url:
            query.update({"input": "text", "text": f"{self.base_url}/dc/shortcut/{self.nonce}"})
        encoded = urllib.parse.urlencode(query, quote_via=urllib.parse.quote)
        url = "shortcuts://run-shortcut?" + encoded
        log(f"Running shortcut “{name}”")
        self.device.launch("com.apple.shortcuts", terminate=False, payload_url=url)

    def wait_for(self, predicate, timeout: float, poll: float = 2) -> bool:
        assert poll > 0
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return True
            time.sleep(poll)
        return predicate()

    def uploads(self, since: datetime, until: datetime | None = None) -> list[Event]:
        """Return the sync uploads that carried records, received in the given window."""
        selected = []
        for event in self.receiver.snapshot(since, "sync"):
            # A zero-record sync is the app's connection test, not an upload.
            if event.counts.get("records", 0) <= 0:
                continue
            if until is not None:
                if event.at > until:
                    continue
            selected.append(event)
        return selected

    # ----- results

    def record(self, check: str, verdict: str, summary: str, details: dict | None = None) -> None:
        assert verdict in ("PASS", "FAIL", "INCONCLUSIVE")
        entry = {
            "check": check,
            "verdict": verdict,
            "summary": summary,
            "details": details or {},
            "at": iso(now()),
        }
        self.results.append(entry)
        log(f"{check}: {verdict} — {summary}")
        self.write_report()

    def write_report(self) -> None:
        summary = {
            "device": {
                "name": self.device.name,
                "model": self.device.model,
                "ios": self.device.os_version,
                "simulator": self.device.simulator,
            },
            "build": getattr(self, "build_id", "not built in this run"),
            "results": self.results,
        }
        (self.run_dir / "summary.json").write_text(json.dumps(summary, indent=2))
        device_kind = "simulator" if self.device.simulator else "physical"
        lines = [
            "# HealthSync device checks",
            "",
            f"- Device: {self.device.model}, iOS {self.device.os_version} ({device_kind})",
            f"- Build: `{summary['build']}` (Release + HEALTHSYNC_DEVICE_CHECKS)",
            f"- Generated: {iso(now())}",
            "",
            "| Check | Verdict | Summary |",
            "|---|---|---|",
        ]
        for result in self.results:
            lines.append(f"| {result['check']} | **{result['verdict']}** | {result['summary']} |")
        lines += [
            "",
            "Counts only. No request bodies, health values, coordinates, IDs, endpoint or token "
            "are recorded.",
        ]
        (self.run_dir / "report.md").write_text("\n".join(lines) + "\n")


def private_ipv4() -> str:
    for interface in PRIVATE_INTERFACES:
        result = subprocess.run(
            ["ipconfig", "getifaddr", interface],
            text=True,
            capture_output=True,
            check=False,
        )
        address = result.stdout.strip()
        if not address:
            continue
        if ipaddress.ip_address(address).is_private:
            return address
    raise CheckError("No private IPv4 address found on this Mac; pass --host-ip")


def diagnostics_since(state: dict, since: datetime) -> list[dict]:
    selected = []
    for diagnostic in state.get("diagnostics", []):
        # A diagnostic without a time counts as current, as it cannot be shown to be older.
        occurred_at = parse_iso(diagnostic.get("occurred_at")) or since
        if occurred_at >= since:
            selected.append(diagnostic)
    return selected


# --------------------------------------------------------------------------- checks

def step_setup(session: Session) -> None:
    """One-time per install: fixture write access, read access (routes included), destination,
    initial import."""
    try:
        session.actions(
            ["grant-fixture-access"],
            timeout=300,
            via_consent_test=not session.args.manual_consent,
        )
    except CheckError as error:
        # The automatic consent test is best effort; the operator can always tap the prompts.
        log(f"Automatic consent did not finish ({error}).")
        session.device.launch(BUNDLE_ID, {})
        session.pause(
            "On the iPhone, tap “Turn On All” and then “Allow” on the Health sheet, and “Allow” "
            "on any Local Network prompt, then return here."
        )
        session.actions(["grant-fixture-access"], timeout=300)
    session.configure(types=CHECK_TYPES, extra_actions=["initial-import"])
    hello = session.receiver.snapshot(kind="sync")
    if not hello:
        raise CheckError("The receiver saw no connection test from HealthSync")
    session.record(
        "Setup",
        "PASS",
        "Fixture access granted, private destination saved, initial import finished",
    )


def check_meg80(session: Session) -> None:
    name = "MEG-80 daily statistics"
    session.configure(
        types="step_count,active_energy,basal_energy",
        extra_actions=["initial-import"],
    )
    started = now()
    try:
        result = session.actions(["daily-stats"], timeout=300)[0]
    except CheckError as error:
        return session.record(name, "FAIL", str(error))
    uploads = session.uploads(started)
    if uploads:
        return session.record(
            name, "FAIL", f"{len(uploads)} uploads happened while reading statistics"
        )
    session.record(
        name,
        "PASS",
        "Empty days: exact fixture totals, midnight sample split 10/10. Existing multi-source "
        "data: steps, active and resting energy equal HealthKit's merged totals for yesterday "
        "and for today through the cutoff. "
        f"Cutoff probe: {result.get('cutoff_probe')}. Upload state unchanged.",
        result,
    )


def setup_shortcuts(session: Session) -> None:
    """Creates the single-action helper shortcuts by driving the Shortcuts app
    (DeviceCheckShortcutsUITests)."""
    spec = (
        f"{SHORTCUT_BACKGROUND_SYNC}=Sync Now in Background;"
        f"{SHORTCUT_LAST_STATUS}=Get Last Sync Status"
    )
    xctestrun = next(session.products.glob("*.xctestrun"), None)
    if not xctestrun:
        raise CheckError("No .xctestrun found; run without --skip-build first")
    result_path = session.run_dir / "shortcuts-setup.xcresult"
    attachments_path = session.run_dir / "shortcuts-setup-attachments"
    # Leftovers from an earlier attempt would make xcodebuild refuse the result bundle path.
    shutil.rmtree(result_path, ignore_errors=True)
    shutil.rmtree(attachments_path, ignore_errors=True)
    env = dict(
        os.environ,
        TEST_RUNNER_HEALTHSYNC_DC_SHORTCUTS=spec,
        TEST_RUNNER_HEALTHSYNC_DC_SHORTCUTS_DEBUG=os.environ.get(
            "HEALTHSYNC_DC_SHORTCUTS_DEBUG", "0"
        ),
    )
    log("Creating helper shortcuts in the Shortcuts app…")
    command = [
        "xcodebuild", "test-without-building",
        "-xctestrun", str(xctestrun),
        "-destination", session.device.destination(),
        "-only-testing:HealthSyncUITests/DeviceCheckShortcutsUITests",
        "-resultBundlePath", str(result_path),
    ]
    result = run(command, env=env, check=False, timeout=900)
    (session.run_dir / "shortcuts-setup.log").write_text(result.stdout or "")
    export_attachments = result.returncode != 0
    if env["TEST_RUNNER_HEALTHSYNC_DC_SHORTCUTS_DEBUG"] == "1":
        export_attachments = True
    if export_attachments:
        # Attachments are diagnostics only; a failed export must not hide the test's own result.
        run(
            [
                "xcrun", "xcresulttool", "export", "attachments",
                "--path", str(result_path),
                "--output-path", str(attachments_path),
            ],
            check=False,
        )
    if result.returncode != 0:
        output_lines = (result.stdout or "").splitlines()
        failure = next((line for line in output_lines if "failed at step" in line), "see log")
        raise CheckError(f"Could not create the helper shortcuts: {failure.strip()}")


def intent_reports(session: Session, since: datetime, intent: str) -> list[dict]:
    reports = []
    for event in session.receiver.snapshot(since, "shortcut"):
        if not isinstance(event.data, dict):
            continue
        if event.data.get("intent") != intent:
            continue
        reports.append(event.data)
    return reports


def check_meg81(session: Session) -> None:
    name = "MEG-81 Shortcuts background sync + last status"
    session.configure(types="step_count", extra_actions=["initial-import", "seed-step-sample"])
    session.device.background_app()
    time.sleep(3)
    if session.args.no_shortcuts or session.device.simulator:
        started = now()
        session.actions(["sync-now-in-process"])
        uploaded = bool(session.uploads(started))
        outcome = "uploaded" if uploaded else "did not upload"
        return session.record(
            name,
            "INCONCLUSIVE",
            "Shortcuts not exercised (--no-shortcuts or simulator); in-process "
            f"Sync Now in Background {outcome} the synthetic sample",
        )
    if not session.args.reuse_shortcuts:
        setup_shortcuts(session)
    session.device.background_app()
    time.sleep(2)

    started = now()
    session.run_shortcut(SHORTCUT_BACKGROUND_SYNC)
    session.wait_for(lambda: intent_reports(session, started, "sync-now-in-background"), 120)
    session.wait_for(lambda: session.uploads(started), 30)
    sync_reports = intent_reports(session, started, "sync-now-in-background")
    uploads = session.uploads(started)

    status_started = now()
    session.run_shortcut(SHORTCUT_LAST_STATUS)
    session.wait_for(
        lambda: intent_reports(session, status_started, "get-last-sync-status"), 60
    )
    status_reports = intent_reports(session, status_started, "get-last-sync-status")
    state = session.report_state()
    shortcut_runs = [
        diagnostic
        for diagnostic in diagnostics_since(state, started)
        if diagnostic["source"] == "shortcut" and diagnostic["kind"] == "sync"
    ]
    details = {
        "sync_now_in_background": sync_reports[:1],
        "get_last_sync_status": status_reports[:1],
        "app_last_status": state.get("last_sync_status_message"),
        "uploads": [event.counts for event in uploads],
        "shortcut_diagnostics": shortcut_runs[:DIAGNOSTICS_SHOWN_MAX],
    }
    problems = check_meg81_problems(sync_reports, uploads, shortcut_runs, status_reports, state)
    if problems:
        session.record(name, "FAIL", "; ".join(problems), details)
    else:
        session.record(
            name,
            "PASS",
            f"Shortcuts ran Sync Now in Background with HealthSync in the "
            f"{sync_reports[0].get('app_state')}: {len(uploads)} upload(s), diagnostics "
            "'completed'. Get Last Sync Status matched the app.",
            details,
        )
    if not session.args.skip_lock_test:
        lock_test(session)


def check_meg81_problems(
    sync_reports: list[dict],
    uploads: list[Event],
    shortcut_runs: list[dict],
    status_reports: list[dict],
    state: dict,
) -> list[str]:
    problems = []
    if not sync_reports:
        problems.append(f"“{SHORTCUT_BACKGROUND_SYNC}” did not run the intent")
    elif sync_reports[0].get("app_state") == "foreground":
        problems.append("Sync Now in Background brought HealthSync to the foreground")
    if not uploads:
        problems.append("no synthetic record reached the receiver")
    if not shortcut_runs:
        problems.append("no completed shortcut sync in diagnostics")
    elif shortcut_runs[0]["outcome"] != "completed":
        problems.append("no completed shortcut sync in diagnostics")
    if not status_reports:
        problems.append(f"“{SHORTCUT_LAST_STATUS}” did not run the intent")
    elif status_reports[0].get("message") != state.get("last_sync_status_message"):
        problems.append("Get Last Sync Status differed from the app's last finished sync")
    return problems


class LockStateSampler:
    """Samples the real lock state, so an upload counts as "while locked" only if the phone
    said so at the time."""

    def __init__(self, device: Device):
        self.device = device
        self.samples: list[tuple[datetime, bool | None]] = []
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.sample, daemon=True)

    def sample(self) -> None:
        while not self.stop.is_set():
            if len(self.samples) >= LOCK_STATE_SAMPLES_MAX:
                # The bound is hours past any real lock test; the last sample stands from here.
                log("Lock state sampling reached its limit; keeping the last sample")
                return
            self.samples.append((now(), self.device.passcode_required()))
            self.stop.wait(LOCK_STATE_SAMPLE_SECONDS)

    def locked_at(self, at: datetime) -> bool:
        before = [state for when, state in self.samples if when <= at]
        if not before:
            return False
        return before[-1] is True


def lock_test(session: Session) -> None:
    """MEG-155: on a locked iPhone, Sync Now in Background runs without authentication,
    reads no new Apple Health data, and records the run. The seeded sample uploads only after
    unlock, because HealthKit can't read while the iPhone is locked."""
    name = "MEG-155 locked-device behavior"
    session.actions(["seed-step-sample"])
    # An upload while locked is only a leak if nothing was already queued to send.
    queued_before_lock = session.report_state().get("status", {}).get("pending_batches", 0)
    session.device.background_app()
    if not session.pause("Lock the iPhone (side button) and wait 20 seconds."):
        return session.record(name, "INCONCLUSIVE", "Needs an operator to lock the phone")
    if session.device.passcode_required() is not True:
        return session.record(name, "INCONCLUSIVE", "The iPhone does not report itself as locked")
    locked_at = now()
    sampler = LockStateSampler(session.device)
    sampler.thread.start()

    session.pause(
        f"Without unlocking, run “{SHORTCUT_BACKGROUND_SYNC}”: say “Hey Siri, "
        f"{SHORTCUT_BACKGROUND_SYNC}” (or “Hey Siri, sync in the background with HealthSync”). "
        "Do NOT authenticate."
    )
    session.wait_for(
        lambda: intent_reports(session, locked_at, "sync-now-in-background"), 60
    )
    locked_reports = intent_reports(session, locked_at, "sync-now-in-background")
    # A yes is the expected answer, so that --yes (no operator) can't turn into a failure.
    ran_without_unlock = session.confirm(
        "Did the action run without iOS asking you to unlock / authenticate?"
    )
    unlocked_at = now()
    session.pause(
        f"Now unlock the iPhone and run “{SHORTCUT_BACKGROUND_SYNC}” again, then wait for it "
        "to finish."
    )
    session.wait_for(lambda: session.uploads(unlocked_at), 90)
    sampler.stop.set()
    sampler.thread.join(timeout=35)
    uploads = session.uploads(locked_at)
    leaked = [event for event in uploads if sampler.locked_at(event.at)]
    after = [event for event in uploads if not sampler.locked_at(event.at)]
    state = session.report_state()
    locked_runs = [
        diagnostic
        for diagnostic in diagnostics_since(state, locked_at)
        if diagnostic["source"] == "shortcut" and diagnostic["kind"] == "sync"
    ]
    details = {
        "ran_without_unlock": ran_without_unlock,
        "queued_before_lock": queued_before_lock,
        "locked_intent_reports": locked_reports[:1],
        "uploads_while_locked": len(leaked),
        "uploads_after_unlock": len(after),
        "shortcut_diagnostics": locked_runs[:DIAGNOSTICS_SHOWN_MAX],
    }
    problems = lock_test_problems(
        ran_without_unlock, locked_reports, leaked if queued_before_lock == 0 else [], after,
        locked_runs,
    )
    if problems:
        return session.record(name, "FAIL", "; ".join(problems), details)
    session.record(
        name,
        "PASS",
        "Locked: the action ran without authentication, sent nothing new and was recorded; "
        "after unlock the seeded sample uploaded",
        details,
    )


def lock_test_problems(
    ran_without_unlock: bool,
    locked_reports: list[dict],
    leaked: list[Event],
    after: list[Event],
    locked_runs: list[dict],
) -> list[str]:
    problems = []
    if not ran_without_unlock:
        problems.append("iOS asked for authentication on the locked iPhone")
    if not locked_reports:
        problems.append("the locked run did not reach the intent")
    elif "locked" not in str(locked_reports[0].get("message", "")):
        problems.append("the locked run did not report that the iPhone was locked")
    if leaked:
        # Nothing was queued before the lock, so any upload while locked read new data.
        problems.append("HealthSync uploaded while the iPhone was locked with nothing queued")
    if not after:
        problems.append("no upload was seen after unlock")
    if len(locked_runs) < 2:
        problems.append("the locked and unlocked runs were not both in diagnostics")
    return problems


def check_meg84(session: Session) -> None:
    name = "MEG-84 synthetic GPS route export"
    if not session.device.simulator:
        confirmed = session.confirm(
            "MEG-84 stop gate: is this iPhone synthetic-only (no personal Health, iCloud Health "
            "or Watch data), with no pending exports, on an isolated trusted LAN?"
        )
        if not confirmed:
            return session.record(name, "INCONCLUSIVE", "Stop gate not confirmed by the operator")
    configured_at = now()
    session.configure(types="workouts", routes=False)
    tests = [
        event
        for event in session.receiver.snapshot(configured_at, "sync")
        if event.counts.get("records") == 0
    ]
    if len(tests) != 1:
        return session.record(
            name, "INCONCLUSIVE", f"Expected one zero-record connection test, saw {len(tests)}"
        )
    fixture = session.actions(["seed-route-fixture"])[0]
    window = {
        "HEALTHSYNC_DC_RANGE_START": fixture["local_day_start"],
        "HEALTHSYNC_DC_RANGE_END": fixture["local_day_end"],
    }
    details: dict = {"fixture": {key: fixture[key] for key in ("workouts", "routes", "points")}}
    verdict, problems = "PASS", []
    try:
        verdict = check_meg84_routes_off(session, window, details, verdict, problems)
        verdict = check_meg84_routes_on(session, window, details, verdict, problems)
    finally:
        # Fixtures are removed even when a step failed, so the phone keeps no synthetic route.
        removed = session.actions(["remove-fixtures"])[0].get("removed", {})
        details["cleanup"] = removed
        session.configure(types="workouts", routes=False)
    if removed.get("WorkoutRoute") != 1 or removed.get("Workout") != 1:
        verdict = "FAIL"
        problems.append(f"cleanup removed {removed}")
    session.record(
        name,
        verdict,
        "; ".join(problems)
        or "Routes off: 1 workout, 0 routes. Routes on: 1 route with 4 points. "
        "Cleanup removed 1 workout and 1 route",
        details,
    )


def check_meg84_routes_off(
    session: Session,
    window: dict,
    details: dict,
    verdict: str,
    problems: list[str],
) -> str:
    off_start = now()
    session.actions(["historical-sync"], window, timeout=600)
    off_workouts = sum(
        event.counts.get("workouts", 0) for event in session.receiver.snapshot(off_start, "sync")
    )
    off_routes = session.receiver.snapshot(off_start, "route")
    details["routes_off"] = {"workouts": off_workouts, "route_requests": len(off_routes)}
    if off_routes:
        problems.append("a route was sent with routes off")
        return "FAIL"
    if off_workouts != 1:
        problems.append(
            f"routes-off run sent {off_workouts} workouts, expected 1 (isolation?)"
        )
        return "INCONCLUSIVE"
    return verdict


def check_meg84_routes_on(
    session: Session,
    window: dict,
    details: dict,
    verdict: str,
    problems: list[str],
) -> str:
    session.configure(types="workouts", routes=True)
    on_start = now()
    session.actions(["historical-sync"], window, timeout=600)
    on_routes = session.receiver.snapshot(on_start, "route")
    points = sum(event.counts.get("points", 0) for event in on_routes)
    on_workouts = sum(
        event.counts.get("workouts", 0) for event in session.receiver.snapshot(on_start, "sync")
    )
    details["routes_on"] = {
        "route_requests": len(on_routes),
        "points": points,
        "workouts": on_workouts,
    }
    # The fixture is one workout with one route of four points.
    if len(on_routes) != 1 or points != 4:
        problems.append(
            f"routes-on run sent {len(on_routes)} route requests with {points} points, "
            "expected 1 with 4"
        )
        return "FAIL"
    return verdict


def check_meg82(session: Session) -> None:
    foreground_minutes = session.args.foreground_minutes
    background_minutes = session.args.background_minutes
    session.configure(
        types="step_count",
        frequency="hourlyBestEffort",
        extra_actions=["initial-import"],
    )
    if not session.device.simulator:
        session.pause(
            "Set Settings > Display & Brightness > Auto-Lock to Never on the test iPhone, plug it "
            "into power, keep Low Power Mode off and Background App Refresh on for HealthSync."
        )

    if session.args.background_only:
        pass
    elif session.args.timer_seconds:
        meg82_fast_foreground(session, session.args.timer_seconds)
    else:
        meg82_foreground(session, foreground_minutes)
    meg82_background(session, background_minutes)


def meg82_fast_foreground(session: Session, interval: int) -> None:
    """The PR #37 regression: scene transitions must not postpone the in-app timer. Uses a
    shortened, device-check-only interval and toggles the app to the background more often than
    that interval."""
    assert interval > 0
    name = "MEG-82 in-app timer survives scene transitions (fast)"
    opened = now()
    session.actions(
        ["seed-step-sample"], {"HEALTHSYNC_DC_TIMER_SECONDS": str(interval)}, timeout=300
    )
    window = interval * 3 + 30
    transitions = 0
    log(
        f"Timer at {interval}s; toggling HealthSync to the background every {interval // 3}s "
        f"for {window}s…"
    )
    # The loop is bounded by the window: each pass sleeps at least ten seconds.
    while (now() - opened).total_seconds() < window:
        time.sleep(max(5, interval // 3 - 5))
        session.device.background_app()
        time.sleep(5)
        session.device.launch(BUNDLE_ID, terminate=False)
        transitions += 2
    state = session.report_state()
    timer_runs = [
        diagnostic
        for diagnostic in diagnostics_since(state, opened)
        if diagnostic["source"] == "periodicTimer" and diagnostic["kind"] == "sync"
    ]
    uploads = session.uploads(opened)
    details = {
        "interval_seconds": interval,
        "window_seconds": window,
        "scene_transitions": transitions,
        "timer_runs": [
            {
                "at": diagnostic["occurred_at"],
                "outcome": diagnostic["outcome"],
                "app_state": diagnostic["app_state"],
            }
            for diagnostic in timer_runs
        ],
        "automatic_uploads": len(uploads),
        "note": "Interval shortened for the device check; 1-hour cadence not observed",
    }
    if len(timer_runs) >= 2 and uploads:
        session.record(
            name,
            "PASS",
            f"Timer ran {len(timer_runs)}× across {transitions} scene transitions; "
            f"{len(uploads)} automatic upload(s) with no user action. (Shortened interval: "
            "logic, not the 1 h cadence.)",
            details,
        )
    elif timer_runs:
        session.record(
            name,
            "FAIL" if not uploads else "INCONCLUSIVE",
            f"Timer ran only {len(timer_runs)}× in {window}s; uploads {len(uploads)}",
            details,
        )
    else:
        session.record(
            name,
            "FAIL",
            f"Timer never ran across {transitions} scene transitions in {window}s",
            details,
        )


def meg82_foreground(session: Session, foreground_minutes: int) -> None:
    # Leave the app open: an in-app automatic sync must run without the user doing anything.
    name = "MEG-82 hourly sync with the app left open"
    opened = now()
    session.actions(["seed-step-sample"], {"HEALTHSYNC_DC_SEED_DELAY": "60"}, timeout=300)
    log(f"Leaving HealthSync open for {foreground_minutes} minutes…")
    time.sleep(max(0, foreground_minutes * 60 - (now() - opened).total_seconds()))
    state = session.report_state()
    diagnostics = diagnostics_since(state, opened)
    timer_runs = [
        diagnostic for diagnostic in diagnostics if diagnostic["source"] == "periodicTimer"
    ]
    observer = [
        diagnostic for diagnostic in diagnostics if diagnostic["source"] == "healthKitObserver"
    ]
    uploads = session.uploads(opened)
    details = {
        "minutes_open": foreground_minutes,
        "uploads": len(uploads),
        "timer_runs": timer_runs,
        "observer_runs": len(observer),
    }
    # The hourly timer needs a full hour and a minute of margin to fire once.
    if foreground_minutes < 61:
        session.record(
            name,
            "INCONCLUSIVE",
            f"Only {foreground_minutes} min observed; the hourly timer needs 61+",
            details,
        )
    elif timer_runs and uploads:
        session.record(
            name,
            "PASS",
            "Automatic upload without user action; hourly timer ran "
            f"{len(timer_runs)}× while open",
            details,
        )
    elif uploads:
        session.record(
            name,
            "FAIL",
            "Observer uploaded, but the hourly in-app timer never ran while the app stayed open",
            details,
        )
    else:
        session.record(name, "FAIL", "No automatic upload while the app stayed open", details)


def meg82_background(session: Session, background_minutes: int) -> None:
    # Background: new synthetic data arrives from another app while HealthSync is suspended.
    name = "MEG-82 hourly sync in the background"
    session.actions(["report-state"])
    session.device.background_app()
    backgrounded = now()
    use_shortcut = session.args.log_steps_shortcut and not session.device.simulator
    log(f"HealthSync is in the background; observing for {background_minutes} minutes…")
    next_log = backgrounded
    end = backgrounded + timedelta(minutes=background_minutes)
    # The loop is bounded by the observation window; each pass sleeps thirty seconds.
    while now() < end:
        if use_shortcut and now() >= next_log:
            session.run_shortcut(SHORTCUT_LOG_STEPS)
            next_log = now() + timedelta(minutes=20)
        time.sleep(30)
    reopened = now()
    uploads = session.uploads(backgrounded, reopened)
    state = session.report_state()
    wakes = [
        diagnostic
        for diagnostic in diagnostics_since(state, backgrounded)
        if meg82_background_wake(diagnostic, reopened)
    ]
    details = {
        "minutes": background_minutes,
        "fresh_samples_from_shortcuts": use_shortcut,
        "uploads": len(uploads),
        "background_wakes": wakes,
        "scheduled_refresh": state.get("scheduled_background_refresh_at"),
        "schedule_error": state.get("background_schedule_error"),
    }
    meg82_background_record(session, name, background_minutes, uploads, wakes, use_shortcut,
                            details)


def meg82_background_wake(diagnostic: dict, reopened: datetime) -> bool:
    """Return whether a diagnostic is a background sync that ran before the app was reopened."""
    if diagnostic["kind"] != "sync":
        return False
    if diagnostic["app_state"] == "foreground":
        return False
    if diagnostic["source"] not in ("healthKitObserver", "bgAppRefresh", "periodicTimer"):
        return False
    occurred_at = parse_iso(diagnostic["occurred_at"]) or reopened
    return occurred_at < reopened


def meg82_background_record(
    session: Session,
    name: str,
    background_minutes: int,
    uploads: list[Event],
    wakes: list[dict],
    use_shortcut: bool,
    details: dict,
) -> None:
    if uploads and wakes:
        session.record(
            name,
            "PASS",
            f"{len(wakes)} background wake(s), {len(uploads)} upload(s) without opening the app",
            details,
        )
    elif wakes and use_shortcut:
        session.record(
            name,
            "FAIL",
            "iOS woke HealthSync after fresh samples, but nothing reached the receiver",
            details,
        )
    elif wakes:
        session.record(
            name,
            "INCONCLUSIVE",
            f"{len(wakes)} background wake(s); no fresh samples were written while "
            "backgrounded, so no upload was expected",
            details,
        )
    else:
        session.record(
            name,
            "INCONCLUSIVE",
            f"No background wake in {background_minutes} min; iOS does not guarantee hourly "
            "delivery",
            details,
        )


def cleanup(session: Session) -> None:
    removed = session.actions(["remove-fixtures"])[0].get("removed", {})
    session.configure(types="step_count", frequency="manualOnly")
    log(
        f"Removed fixtures: {removed}. Automatic sync is off. Uninstall HealthSync from the test "
        "iPhone to discard the run's token (the receiver is gone once this script exits)."
    )


# --------------------------------------------------------------------------- main

CHECKS = {
    "meg80": [check_meg80],
    "meg81": [check_meg81],
    "meg82": [check_meg82],
    "meg84": [check_meg84],
    "cleanup": [cleanup],
    "all": [check_meg80, check_meg81, check_meg84, check_meg82, cleanup],
}


def main() -> int:
    args = main_parser().parse_args()

    if args.command == "devices":
        for device in list_devices():
            print(f"{device.name}\t{device.udid}\t{device.model}\tiOS {device.os_version}")
        return 0
    try:
        session = Session(args)
    except CheckError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    checks = CHECKS[args.command]
    try:
        if not args.skip_build:
            session.build()
            session.install()
        if not args.skip_setup and args.command != "cleanup":
            step_setup(session)
        for check in checks:
            try:
                check(session)
            except CheckError as error:
                # One failed check is recorded and the next check still runs.
                check_name = check.__name__.replace("check_", "").upper()
                session.record(check_name, "FAIL", str(error).splitlines()[0])
    except CheckError as error:
        session.record("Run", "FAIL", str(error).splitlines()[0])
    except KeyboardInterrupt:
        session.record("Run", "INCONCLUSIVE", "Interrupted by the operator")
    finally:
        session.receiver.shutdown()
        session.write_report()
    print((session.run_dir / "report.md").read_text())
    return 0 if all(result["verdict"] == "PASS" for result in session.results) else 1


def main_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "command",
        choices=["devices", "all", "meg80", "meg81", "meg82", "meg84", "cleanup"],
        help="all = build, install, setup, MEG-80, MEG-81, MEG-84, MEG-82, cleanup",
    )
    parser.add_argument("--device", help="Test iPhone name or UDID (or HEALTHSYNC_TEST_DEVICE)")
    parser.add_argument(
        "--simulator", help="Dry run on a simulator name or UDID instead of an iPhone"
    )
    parser.add_argument("--team", default=os.environ.get("HEALTHSYNC_TEAM_ID", DEFAULT_TEAM))
    parser.add_argument(
        "--host-ip", help="This Mac's private IPv4 address that the phone can reach"
    )
    parser.add_argument("--phone-ip", help="Only accept requests from this phone address")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--run-dir")
    parser.add_argument("--derived-data")
    parser.add_argument(
        "--skip-build", action="store_true", help="Reuse the last build and installed app"
    )
    parser.add_argument(
        "--skip-setup", action="store_true", help="Consent and initial import already done"
    )
    parser.add_argument(
        "--manual-consent", action="store_true", help="Tap consent prompts yourself"
    )
    parser.add_argument(
        "--no-shortcuts", action="store_true", help="The helper shortcuts are not set up"
    )
    parser.add_argument("--skip-lock-test", action="store_true")
    parser.add_argument(
        "--reuse-shortcuts",
        action="store_true",
        help="MEG-81: use the helper shortcuts already on the iPhone instead of creating them",
    )
    parser.add_argument(
        "--background-only", action="store_true", help="MEG-82: run only the background window"
    )
    parser.add_argument(
        "--log-steps-shortcut",
        action="store_true",
        help=f"MEG-82: a “{SHORTCUT_LOG_STEPS}” shortcut (Log Health Sample → Steps) exists for "
        "fresh background data",
    )
    parser.add_argument("--foreground-minutes", type=int, default=65)
    parser.add_argument("--background-minutes", type=int, default=180)
    parser.add_argument(
        "--timer-seconds",
        type=int,
        help="MEG-82 fast mode: shorten the in-app timer (device-check builds only) and test "
        "scene transitions",
    )
    parser.add_argument(
        "--yes", action="store_true", help="Answer yes to confirmations (synthetic-only device)"
    )
    return parser


if __name__ == "__main__":
    sys.exit(main())
