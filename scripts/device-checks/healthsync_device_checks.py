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
    kind: str  # sync | route | result | shortcut | rejected
    counts: dict = field(default_factory=dict)
    data: dict | str | None = None


class Receiver(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, host: str, port: int, token: str, nonce: str, phone_ip: str | None, log_path: Path):
        super().__init__((host, port), ReceiverHandler)
        self.token, self.nonce, self.phone_ip, self.log_path = token, nonce, phone_ip, log_path
        self.events: list[Event] = []
        self.lock = threading.Lock()

    def peer_allowed(self, address: str) -> bool:
        if self.phone_ip:
            return address in (self.phone_ip, "127.0.0.1")
        ip = ipaddress.ip_address(address)
        return ip.is_private or ip.is_loopback

    def record(self, event: Event) -> None:
        with self.lock:
            self.events.append(event)
        line = {"at": iso(event.at), "kind": event.kind, "counts": event.counts}
        if event.kind in ("result", "shortcut"):
            line["data"] = event.data
        with self.log_path.open("a") as handle:
            handle.write(json.dumps(line, sort_keys=True) + "\n")

    def snapshot(self, since: datetime | None = None, kind: str | None = None) -> list[Event]:
        with self.lock:
            return [e for e in self.events if (since is None or e.at >= since) and (kind is None or e.kind == kind)]


class ReceiverHandler(BaseHTTPRequestHandler):
    server: Receiver

    def do_POST(self) -> None:  # noqa: N802
        if not self.server.peer_allowed(self.client_address[0]):
            self.server.record(Event(now(), "rejected", {"reason": "peer"}))
            return self.respond(403, {"detail": "peer not allowed"})
        length = int(self.headers.get("Content-Length", "0"))
        if length > 64 * 1024 * 1024:
            return self.respond(413, {"detail": "too large"})
        body = self.rfile.read(length)
        path = urllib.parse.urlparse(self.path).path
        if path in (f"/dc/result/{self.server.nonce}", f"/dc/shortcut/{self.server.nonce}"):
            kind = "result" if "/result/" in path else "shortcut"
            try:
                data = json.loads(body)
            except ValueError:
                data = body.decode("utf-8", "replace")[:500]
            self.server.record(Event(now(), kind, data=data))
            return self.respond(200, {"ok": True})
        if self.headers.get("Authorization") != f"Bearer {self.server.token}":
            self.server.record(Event(now(), "rejected", {"reason": "auth"}))
            return self.respond(401, {"detail": "Invalid test credential"})
        try:
            payload = json.loads(body or b"{}")
        except ValueError:
            return self.respond(400, {"detail": "invalid json"})
        if path == "/api/apple-health/sync":
            counts = {k: len(v) for k, v in payload.items() if isinstance(v, list)}
            counts["records"] = sum(counts.get(k, 0) for k in ("metrics", "workouts", "deletions"))
            self.server.record(Event(now(), "sync", counts))
            return self.respond(200, {"ok": True, "received": counts["records"], "duplicates": 0,
                                      "deleted": counts.get("deletions", 0)})
        if path == "/api/apple-health/routes":
            counts = {"points": len(payload.get("points") or []),
                      "deleted_routes": len(payload.get("deleted_route_ids") or [])}
            self.server.record(Event(now(), "route", counts))
            return self.respond(200, {"ok": True})
        self.respond(404, {"detail": "Not found"})

    def respond(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_args) -> None:
        pass


# --------------------------------------------------------------------------- device

def run(cmd: list[str], *, env: dict | None = None, check: bool = True, timeout: int | None = None,
        capture: bool = True) -> subprocess.CompletedProcess:
    result = subprocess.run(cmd, env=env, text=True, timeout=timeout,
                            stdout=subprocess.PIPE if capture else None,
                            stderr=subprocess.STDOUT if capture else None)
    if check and result.returncode != 0:
        tail = (result.stdout or "")[-3000:]
        raise CheckError(f"Command failed ({result.returncode}): {' '.join(cmd[:4])} …\n{tail}")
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
        result = run(["xcrun", "devicectl", "device", "info", "lockState", "--device", self.udid],
                     check=False, timeout=30)
        for line in (result.stdout or "").splitlines():
            if "passcodeRequired:" in line:
                return line.split(":", 1)[1].strip().lower() == "true"
        return None

    def install(self, app: Path) -> None:
        if self.simulator:
            run(["xcrun", "simctl", "boot", self.udid], check=False)
            run(["xcrun", "simctl", "install", self.udid, str(app)])
        else:
            run(["xcrun", "devicectl", "device", "install", "app", "--device", self.udid, str(app)], timeout=600)

    def launch(self, bundle: str, env: dict[str, str] | None = None, terminate: bool = True,
               payload_url: str | None = None) -> None:
        env = env or {}
        if self.simulator:
            if payload_url:
                run(["xcrun", "simctl", "openurl", self.udid, payload_url])
                return
            child = dict(os.environ, **{f"SIMCTL_CHILD_{k}": v for k, v in env.items()})
            cmd = ["xcrun", "simctl", "launch"] + (["--terminate-running-process"] if terminate else [])
            run(cmd + [self.udid, bundle], env=child)
            return
        cmd = ["xcrun", "devicectl", "device", "process", "launch", "--device", self.udid]
        if terminate:
            cmd.append("--terminate-existing")
        if env:
            cmd += ["--environment-variables", json.dumps(env)]
        if payload_url:
            cmd += ["--payload-url", payload_url]
        run(cmd + [bundle], timeout=120)

    def background_app(self) -> None:
        """Brings Settings to the front so HealthSync moves to the background without being quit."""
        self.launch("com.apple.Preferences", terminate=False)


def list_devices() -> list[Device]:
    out = Path(os.environ.get("TMPDIR", "/tmp")) / f"hsdc-devices-{os.getpid()}.json"
    run(["xcrun", "devicectl", "list", "devices", "--json-output", str(out)], check=False)
    devices: list[Device] = []
    try:
        for item in json.loads(out.read_text())["result"]["devices"]:
            hardware, props, conn = item.get("hardwareProperties", {}), item.get("deviceProperties", {}), item.get("connectionProperties", {})
            if hardware.get("reality") == "simulated" or conn.get("pairingState") != "paired":
                continue
            # The CoreDevice tunnel drops when idle; a lock-state query brings it back if the phone is attached.
            if conn.get("tunnelState") != "connected" and run(
                    ["xcrun", "devicectl", "device", "info", "lockState", "--device", hardware.get("udid", "")],
                    check=False, timeout=60).returncode != 0:
                continue
            devices.append(Device(hardware.get("udid", ""), props.get("name", ""), False,
                                  props.get("osVersionNumber", "?"), hardware.get("marketingName", "?")))
    except (OSError, KeyError, ValueError):
        pass
    finally:
        out.unlink(missing_ok=True)
    return devices


def resolve_device(args) -> Device:
    if args.simulator:
        data = json.loads(run(["xcrun", "simctl", "list", "devices", "--json"]).stdout)
        for runtime, sims in data["devices"].items():
            for sim in sims:
                if args.simulator in (sim["udid"], sim["name"]) and sim.get("isAvailable"):
                    return Device(sim["udid"], sim["name"], True, runtime.rsplit(".", 1)[-1].replace("iOS-", "").replace("-", "."), sim["name"])
        raise CheckError(f"No available simulator named {args.simulator!r}")
    connected = list_devices()
    wanted = args.device or os.environ.get("HEALTHSYNC_TEST_DEVICE")
    if not wanted:
        names = ", ".join(f"{d.name} ({d.udid})" for d in connected) or "none"
        raise CheckError(f"Pass --device with the test iPhone's name or UDID. Connected: {names}")
    for device in connected:
        if wanted in (device.udid, device.name):
            return device
    raise CheckError(f"Test iPhone {wanted!r} is not connected and unlocked. Connect it by USB or the same "
                     "Wi-Fi, unlock it, trust this Mac, and enable Developer Mode.")


# --------------------------------------------------------------------------- session

class Session:
    def __init__(self, args):
        self.args = args
        self.device = resolve_device(args)
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        self.run_dir = Path(args.run_dir or REPO / ".build" / "device-checks" / "runs" / stamp)
        self.run_dir.mkdir(parents=True, exist_ok=True)
        self.derived = Path(args.derived_data or REPO / ".build" / "device-checks" / "DerivedData")
        self.token = secrets.token_urlsafe(32)
        self.nonce = secrets.token_hex(8)
        self.host = "127.0.0.1" if self.device.simulator else (args.host_ip or private_ipv4())
        self.receiver = Receiver(self.host, args.port, self.token, self.nonce, args.phone_ip,
                                 self.run_dir / "receiver-events.jsonl")
        self.base_url = f"http://{self.host}:{self.receiver.server_address[1]}"
        threading.Thread(target=self.receiver.serve_forever, daemon=True).start()
        self.results: list[dict] = []
        self.sequence = 0
        log(f"Device: {self.device.name} ({self.device.model}, iOS {self.device.os_version}, "
            f"{'simulator' if self.device.simulator else 'physical'})")
        log(f"Receiver: {self.base_url} · run directory {self.run_dir}")

    # ----- prompts

    def confirm(self, question: str) -> bool:
        if self.args.yes:
            return True
        if not sys.stdin.isatty():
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
        cmd = ["xcodebuild", "build-for-testing", "-project", str(REPO / "HealthSync.xcodeproj"),
               "-scheme", "HealthSync", "-configuration", "Release", "-destination", destination,
               "-derivedDataPath", str(self.derived), "ENABLE_TESTABILITY=YES",
               "SWIFT_ACTIVE_COMPILATION_CONDITIONS=HEALTHSYNC_DEVICE_CHECKS"]
        if not self.device.simulator:
            cmd += ["-allowProvisioningUpdates", f"DEVELOPMENT_TEAM={self.args.team}", "CODE_SIGN_STYLE=Automatic"]
        result = run(cmd, check=False, timeout=1800)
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
        env = {"HEALTHSYNC_DC_BACKEND_URL": self.base_url, "HEALTHSYNC_DC_TOKEN": self.token,
               "HEALTHSYNC_DC_RESULT_URL": f"{self.base_url}/dc/result/{self.nonce}",
               "HEALTHSYNC_DC_SHORTCUT_URL": f"{self.base_url}/dc/shortcut/{self.nonce}"}
        env.update({k: str(v) for k, v in (extra or {}).items()})
        return env

    def actions(self, actions: list[str], extra: dict | None = None, timeout: int = 300,
                via_consent_test: bool = False) -> list[dict]:
        self.sequence += 1
        run_id = f"r{self.sequence}-{secrets.token_hex(3)}"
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
                consent.wait(timeout=timeout + 120)

    def wait_for_results(self, actions: list[str], since: datetime, timeout: int) -> list[dict]:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            done = [e.data for e in self.receiver.snapshot(since, "result") if isinstance(e.data, dict)]
            if any(r.get("status") == "failed" for r in done) or len(done) >= len(actions):
                for r in done:
                    (self.run_dir / f"app-{self.sequence}-{r.get('action')}.json").write_text(json.dumps(r, indent=2))
                failed = [r for r in done if r.get("status") == "failed"]
                if failed:
                    raise CheckError(f"App action {failed[0].get('action')} failed: {failed[0].get('error')}")
                return done
            time.sleep(2)
        raise CheckError(f"Timed out after {timeout}s waiting for app actions {actions}. Is the phone unlocked, on the "
                         f"same network as {self.host}, and has HealthSync been allowed Local Network access?")

    def start_consent_test(self, env: dict, timeout: int) -> subprocess.Popen:
        xctestrun = next(self.products.glob("*.xctestrun"), None)
        if not xctestrun:
            raise CheckError("No .xctestrun found; run the build step first")
        child = dict(os.environ)
        child.update({f"TEST_RUNNER_{k}": v for k, v in env.items()})
        child["TEST_RUNNER_HEALTHSYNC_DC_CONSENT_SECONDS"] = str(min(timeout, 240))
        cmd = ["xcodebuild", "test-without-building", "-xctestrun", str(xctestrun),
               "-destination", self.device.destination(),
               "-only-testing:HealthSyncUITests/DeviceCheckConsentUITests",
               "-resultBundlePath", str(self.run_dir / f"consent-{self.sequence}.xcresult")]
        log("Running the consent UI test to tap HealthKit and Local Network prompts…")
        handle = (self.run_dir / f"consent-{self.sequence}.log").open("w")
        return subprocess.Popen(cmd, env=child, stdout=handle, stderr=subprocess.STDOUT, text=True)

    def configure(self, *, types: str, frequency: str = "manualOnly", routes: bool = False,
                  sync_on_open: bool = False, extra_actions: list[str] | None = None) -> list[dict]:
        return self.actions(["configure"] + (extra_actions or []), {
            "HEALTHSYNC_DC_TYPES": types, "HEALTHSYNC_DC_FREQUENCY": frequency,
            "HEALTHSYNC_DC_ROUTES": "1" if routes else "0", "HEALTHSYNC_DC_SYNC_ON_OPEN": "1" if sync_on_open else "0",
        }, timeout=900)

    def report_state(self) -> dict:
        return self.actions(["report-state"])[0]

    # ----- shortcuts

    def run_shortcut(self, name: str, with_result_url: bool = False) -> None:
        query = {"name": name}
        if with_result_url:
            query.update({"input": "text", "text": f"{self.base_url}/dc/shortcut/{self.nonce}"})
        url = "shortcuts://run-shortcut?" + urllib.parse.urlencode(query, quote_via=urllib.parse.quote)
        log(f"Running shortcut “{name}”")
        self.device.launch("com.apple.shortcuts", terminate=False, payload_url=url)

    def wait_for(self, predicate, timeout: float, poll: float = 2) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return True
            time.sleep(poll)
        return predicate()

    def uploads(self, since: datetime, until: datetime | None = None) -> list[Event]:
        return [e for e in self.receiver.snapshot(since, "sync")
                if e.counts.get("records", 0) > 0 and (until is None or e.at <= until)]

    # ----- results

    def record(self, check: str, verdict: str, summary: str, details: dict | None = None) -> None:
        entry = {"check": check, "verdict": verdict, "summary": summary, "details": details or {}, "at": iso(now())}
        self.results.append(entry)
        log(f"{check}: {verdict} — {summary}")
        self.write_report()

    def write_report(self) -> None:
        summary = {"device": {"name": self.device.name, "model": self.device.model, "ios": self.device.os_version,
                              "simulator": self.device.simulator},
                   "build": getattr(self, "build_id", "not built in this run"), "results": self.results}
        (self.run_dir / "summary.json").write_text(json.dumps(summary, indent=2))
        lines = ["# HealthSync device checks", "",
                 f"- Device: {self.device.model}, iOS {self.device.os_version} "
                 f"({'simulator' if self.device.simulator else 'physical'})",
                 f"- Build: `{summary['build']}` (Release + HEALTHSYNC_DEVICE_CHECKS)",
                 f"- Generated: {iso(now())}", "", "| Check | Verdict | Summary |", "|---|---|---|"]
        lines += [f"| {r['check']} | **{r['verdict']}** | {r['summary']} |" for r in self.results]
        lines += ["", "Counts only. No request bodies, health values, coordinates, IDs, endpoint or token are recorded."]
        (self.run_dir / "report.md").write_text("\n".join(lines) + "\n")


def private_ipv4() -> str:
    for interface in ("en0", "en1", "en2", "en3", "bridge100"):
        result = subprocess.run(["ipconfig", "getifaddr", interface], text=True, capture_output=True)
        address = result.stdout.strip()
        if address and ipaddress.ip_address(address).is_private:
            return address
    raise CheckError("No private IPv4 address found on this Mac; pass --host-ip")


def diagnostics_since(state: dict, since: datetime) -> list[dict]:
    return [d for d in state.get("diagnostics", []) if (parse_iso(d.get("occurred_at")) or since) >= since]


# --------------------------------------------------------------------------- checks

def step_setup(s: Session) -> None:
    """One-time per install: fixture write access, read access (routes included), destination, initial import."""
    try:
        s.actions(["grant-fixture-access"], timeout=300, via_consent_test=not s.args.manual_consent)
    except CheckError as error:
        log(f"Automatic consent did not finish ({error}).")
        s.device.launch(BUNDLE_ID, {})
        s.pause("On the iPhone, tap “Turn On All” and then “Allow” on the Health sheet, and “Allow” on any "
                "Local Network prompt, then return here.")
        s.actions(["grant-fixture-access"], timeout=300)
    s.configure(types=CHECK_TYPES, extra_actions=["initial-import"])
    hello = s.receiver.snapshot(kind="sync")
    if not hello:
        raise CheckError("The receiver saw no connection test from HealthSync")
    s.record("Setup", "PASS", "Fixture access granted, private destination saved, initial import finished")


def check_meg80(s: Session) -> None:
    s.configure(types="step_count,active_energy,basal_energy", extra_actions=["initial-import"])
    started = now()
    try:
        result = s.actions(["daily-stats"], timeout=300)[0]
    except CheckError as error:
        return s.record("MEG-80 daily statistics", "FAIL", str(error))
    uploads = s.uploads(started)
    if uploads:
        return s.record("MEG-80 daily statistics", "FAIL", f"{len(uploads)} uploads happened while reading statistics")
    s.record("MEG-80 daily statistics", "PASS",
             "Empty days: exact fixture totals, midnight sample split 10/10. Existing multi-source data: steps, active "
             "and resting energy equal HealthKit's merged totals for yesterday and for today through the cutoff. "
             f"Cutoff probe: {result.get('cutoff_probe')}. Upload state unchanged.", result)


def setup_shortcuts(s: Session) -> None:
    """Creates the single-action helper shortcuts by driving the Shortcuts app (DeviceCheckShortcutsUITests)."""
    spec = f"{SHORTCUT_BACKGROUND_SYNC}=Sync Now in Background;{SHORTCUT_LAST_STATUS}=Get Last Sync Status"
    xctestrun = next(s.products.glob("*.xctestrun"), None)
    if not xctestrun:
        raise CheckError("No .xctestrun found; run without --skip-build first")
    result_path = s.run_dir / "shortcuts-setup.xcresult"
    shutil.rmtree(result_path, ignore_errors=True)
    shutil.rmtree(s.run_dir / "shortcuts-setup-attachments", ignore_errors=True)
    env = dict(os.environ, TEST_RUNNER_HEALTHSYNC_DC_SHORTCUTS=spec,
               TEST_RUNNER_HEALTHSYNC_DC_SHORTCUTS_DEBUG=os.environ.get("HEALTHSYNC_DC_SHORTCUTS_DEBUG", "0"))
    log("Creating helper shortcuts in the Shortcuts app…")
    result = run(["xcodebuild", "test-without-building", "-xctestrun", str(xctestrun), "-destination",
                  s.device.destination(), "-only-testing:HealthSyncUITests/DeviceCheckShortcutsUITests",
                  "-resultBundlePath", str(result_path)], env=env, check=False, timeout=900)
    (s.run_dir / "shortcuts-setup.log").write_text(result.stdout or "")
    if result.returncode != 0 or env["TEST_RUNNER_HEALTHSYNC_DC_SHORTCUTS_DEBUG"] == "1":
        run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(result_path),
             "--output-path", str(s.run_dir / "shortcuts-setup-attachments")], check=False)
    if result.returncode != 0:
        failure = next((line for line in (result.stdout or "").splitlines() if "failed at step" in line), "see log")
        raise CheckError(f"Could not create the helper shortcuts: {failure.strip()}")


def intent_reports(s: Session, since: datetime, intent: str) -> list[dict]:
    return [e.data for e in s.receiver.snapshot(since, "shortcut")
            if isinstance(e.data, dict) and e.data.get("intent") == intent]


def check_meg81(s: Session) -> None:
    name = "MEG-81 Shortcuts background sync + last status"
    s.configure(types="step_count", extra_actions=["initial-import", "seed-step-sample"])
    s.device.background_app()
    time.sleep(3)
    if s.args.no_shortcuts or s.device.simulator:
        started = now()
        s.actions(["sync-now-in-process"])
        ok = bool(s.uploads(started))
        return s.record(name, "INCONCLUSIVE", "Shortcuts not exercised (--no-shortcuts or simulator); in-process "
                        f"Sync Now in Background {'uploaded' if ok else 'did not upload'} the synthetic sample")
    if not s.args.reuse_shortcuts:
        setup_shortcuts(s)
    s.device.background_app()
    time.sleep(2)

    started = now()
    s.run_shortcut(SHORTCUT_BACKGROUND_SYNC)
    s.wait_for(lambda: intent_reports(s, started, "sync-now-in-background"), 120)
    s.wait_for(lambda: s.uploads(started), 30)
    sync_reports = intent_reports(s, started, "sync-now-in-background")
    uploads = s.uploads(started)

    status_started = now()
    s.run_shortcut(SHORTCUT_LAST_STATUS)
    s.wait_for(lambda: intent_reports(s, status_started, "get-last-sync-status"), 60)
    status_reports = intent_reports(s, status_started, "get-last-sync-status")
    state = s.report_state()
    shortcut_runs = [d for d in diagnostics_since(state, started) if d["source"] == "shortcut" and d["kind"] == "sync"]
    details = {"sync_now_in_background": sync_reports[:1], "get_last_sync_status": status_reports[:1],
               "app_last_status": state.get("last_sync_status_message"),
               "uploads": [e.counts for e in uploads], "shortcut_diagnostics": shortcut_runs[:3]}
    problems = []
    if not sync_reports:
        problems.append(f"“{SHORTCUT_BACKGROUND_SYNC}” did not run the intent")
    elif sync_reports[0].get("app_state") == "foreground":
        problems.append("Sync Now in Background brought HealthSync to the foreground")
    if not uploads:
        problems.append("no synthetic record reached the receiver")
    if not shortcut_runs or shortcut_runs[0]["outcome"] != "completed":
        problems.append("no completed shortcut sync in diagnostics")
    if not status_reports:
        problems.append(f"“{SHORTCUT_LAST_STATUS}” did not run the intent")
    elif status_reports[0].get("message") != state.get("last_sync_status_message"):
        problems.append("Get Last Sync Status differed from the app's last finished sync")
    if problems:
        s.record(name, "FAIL", "; ".join(problems), details)
    else:
        s.record(name, "PASS", f"Shortcuts ran Sync Now in Background with HealthSync in the "
                 f"{sync_reports[0].get('app_state')}: {len(uploads)} upload(s), diagnostics 'completed'. "
                 "Get Last Sync Status matched the app.", details)
    if not s.args.skip_lock_test:
        lock_test(s)


def lock_test(s: Session) -> None:
    name = "MEG-81 locked-device behavior"
    s.actions(["seed-step-sample"])
    s.device.background_app()
    if not s.pause("Lock the iPhone (side button) and wait 20 seconds."):
        return s.record(name, "INCONCLUSIVE", "Needs an operator to lock the phone")
    if s.device.passcode_required() is not True:
        return s.record(name, "INCONCLUSIVE", "The iPhone does not report itself as locked")
    locked_at = now()
    # Sample the real lock state, so an upload counts as "while locked" only if the phone said so at the time.
    samples: list[tuple[datetime, bool | None]] = []
    stop = threading.Event()

    def sample() -> None:
        while not stop.is_set():
            samples.append((now(), s.device.passcode_required()))
            stop.wait(2)

    sampler = threading.Thread(target=sample, daemon=True)
    sampler.start()

    def locked_at_time(at: datetime) -> bool:
        before = [state for when, state in samples if when <= at]
        return bool(before) and before[-1] is True

    s.pause(f"Without unlocking, run “{SHORTCUT_BACKGROUND_SYNC}”: say “Hey Siri, {SHORTCUT_BACKGROUND_SYNC}” "
            "(or “Hey Siri, sync in the background with HealthSync”). Do NOT authenticate yet.")
    time.sleep(10)
    asked = s.confirm("Did iOS ask you to unlock / authenticate instead of syncing?")
    s.pause("Now authenticate (Face ID / passcode) so the action can run, then wait for it to finish.")
    s.wait_for(lambda: s.uploads(locked_at), 90)
    stop.set()
    sampler.join(timeout=35)
    leaked = [e for e in s.uploads(locked_at) if locked_at_time(e.at)]
    after = [e for e in s.uploads(locked_at) if not locked_at_time(e.at)]
    details = {"asked_to_unlock": asked, "uploads_while_locked": len(leaked), "uploads_after_unlock": len(after)}
    if leaked:
        s.record(name, "FAIL", "HealthSync uploaded while the iPhone was locked", details)
    elif asked and after:
        s.record(name, "PASS", "Locked: iOS required authentication and nothing was sent; after unlock the sync uploaded", details)
    elif asked:
        s.record(name, "INCONCLUSIVE", "Authentication was required, but no upload was seen after unlock", details)
    else:
        s.record(name, "FAIL", "iOS did not require authentication on the locked iPhone", details)


def check_meg84(s: Session) -> None:
    name = "MEG-84 synthetic GPS route export"
    if not s.device.simulator and not s.confirm(
            "MEG-84 stop gate: is this iPhone synthetic-only (no personal Health, iCloud Health or Watch data), "
            "with no pending exports, on an isolated trusted LAN?"):
        return s.record(name, "INCONCLUSIVE", "Stop gate not confirmed by the operator")
    configured_at = now()
    s.configure(types="workouts", routes=False)
    tests = [e for e in s.receiver.snapshot(configured_at, "sync") if e.counts.get("records") == 0]
    if len(tests) != 1:
        return s.record(name, "INCONCLUSIVE", f"Expected one zero-record connection test, saw {len(tests)}")
    fixture = s.actions(["seed-route-fixture"])[0]
    window = {"HEALTHSYNC_DC_RANGE_START": fixture["local_day_start"], "HEALTHSYNC_DC_RANGE_END": fixture["local_day_end"]}
    details: dict = {"fixture": {k: fixture[k] for k in ("workouts", "routes", "points")}}
    verdict, problems = "PASS", []
    try:
        off_start = now()
        s.actions(["historical-sync"], window, timeout=600)
        off_workouts = sum(e.counts.get("workouts", 0) for e in s.receiver.snapshot(off_start, "sync"))
        off_routes = s.receiver.snapshot(off_start, "route")
        details["routes_off"] = {"workouts": off_workouts, "route_requests": len(off_routes)}
        if off_routes:
            verdict = "FAIL"; problems.append("a route was sent with routes off")
        elif off_workouts != 1:
            verdict = "INCONCLUSIVE"; problems.append(f"routes-off run sent {off_workouts} workouts, expected 1 (isolation?)")

        s.configure(types="workouts", routes=True)
        on_start = now()
        s.actions(["historical-sync"], window, timeout=600)
        on_routes = s.receiver.snapshot(on_start, "route")
        points = sum(e.counts.get("points", 0) for e in on_routes)
        details["routes_on"] = {"route_requests": len(on_routes), "points": points,
                                "workouts": sum(e.counts.get("workouts", 0) for e in s.receiver.snapshot(on_start, "sync"))}
        if len(on_routes) != 1 or points != 4:
            verdict = "FAIL"; problems.append(f"routes-on run sent {len(on_routes)} route requests with {points} points, expected 1 with 4")
    finally:
        removed = s.actions(["remove-fixtures"])[0].get("removed", {})
        details["cleanup"] = removed
        s.configure(types="workouts", routes=False)
    if removed.get("WorkoutRoute") != 1 or removed.get("Workout") != 1:
        verdict = "FAIL"; problems.append(f"cleanup removed {removed}")
    s.record(name, verdict, "; ".join(problems) or "Routes off: 1 workout, 0 routes. Routes on: 1 route with 4 points. "
             "Cleanup removed 1 workout and 1 route", details)


def check_meg82(s: Session) -> None:
    fg_minutes, bg_minutes = s.args.foreground_minutes, s.args.background_minutes
    s.configure(types="step_count", frequency="hourlyBestEffort", extra_actions=["initial-import"])
    if not s.device.simulator:
        s.pause("Set Settings > Display & Brightness > Auto-Lock to Never on the test iPhone, plug it into power, "
                "keep Low Power Mode off and Background App Refresh on for HealthSync.")

    if s.args.background_only:
        pass
    elif s.args.timer_seconds:
        meg82_fast_foreground(s, s.args.timer_seconds)
    else:
        meg82_foreground(s, fg_minutes)
    meg82_background(s, bg_minutes)


def meg82_fast_foreground(s: Session, interval: int) -> None:
    """The PR #37 regression: scene transitions must not postpone the in-app timer. Uses a shortened,
    device-check-only interval and toggles the app to the background more often than that interval."""
    name = "MEG-82 in-app timer survives scene transitions (fast)"
    opened = now()
    s.actions(["seed-step-sample"], {"HEALTHSYNC_DC_TIMER_SECONDS": str(interval)}, timeout=300)
    window = interval * 3 + 30
    transitions = 0
    log(f"Timer at {interval}s; toggling HealthSync to the background every {interval // 3}s for {window}s…")
    while (now() - opened).total_seconds() < window:
        time.sleep(max(5, interval // 3 - 5))
        s.device.background_app()
        time.sleep(5)
        s.device.launch(BUNDLE_ID, terminate=False)
        transitions += 2
    state = s.report_state()
    timer_runs = [d for d in diagnostics_since(state, opened) if d["source"] == "periodicTimer" and d["kind"] == "sync"]
    uploads = s.uploads(opened)
    details = {"interval_seconds": interval, "window_seconds": window, "scene_transitions": transitions,
               "timer_runs": [{"at": d["occurred_at"], "outcome": d["outcome"], "app_state": d["app_state"]} for d in timer_runs],
               "automatic_uploads": len(uploads), "note": "Interval shortened for the device check; 1-hour cadence not observed"}
    if len(timer_runs) >= 2 and uploads:
        s.record(name, "PASS", f"Timer ran {len(timer_runs)}× across {transitions} scene transitions; "
                 f"{len(uploads)} automatic upload(s) with no user action. (Shortened interval: logic, not the 1 h cadence.)", details)
    elif timer_runs:
        s.record(name, "FAIL" if not uploads else "INCONCLUSIVE",
                 f"Timer ran only {len(timer_runs)}× in {window}s; uploads {len(uploads)}", details)
    else:
        s.record(name, "FAIL", f"Timer never ran across {transitions} scene transitions in {window}s", details)


def meg82_foreground(s: Session, fg_minutes: int) -> None:
    # Leave the app open: an in-app automatic sync must run without the user doing anything.
    name = "MEG-82 hourly sync with the app left open"
    opened = now()
    s.actions(["seed-step-sample"], {"HEALTHSYNC_DC_SEED_DELAY": "60"}, timeout=300)
    log(f"Leaving HealthSync open for {fg_minutes} minutes…")
    time.sleep(max(0, fg_minutes * 60 - (now() - opened).total_seconds()))
    state = s.report_state()
    timer_runs = [d for d in diagnostics_since(state, opened) if d["source"] == "periodicTimer"]
    observer = [d for d in diagnostics_since(state, opened) if d["source"] == "healthKitObserver"]
    uploads = s.uploads(opened)
    details = {"minutes_open": fg_minutes, "uploads": len(uploads), "timer_runs": timer_runs, "observer_runs": len(observer)}
    if fg_minutes < 61:
        s.record(name, "INCONCLUSIVE", f"Only {fg_minutes} min observed; the hourly timer needs 61+", details)
    elif timer_runs and uploads:
        s.record(name, "PASS", f"Automatic upload without user action; hourly timer ran {len(timer_runs)}× while open", details)
    elif uploads:
        s.record(name, "FAIL", "Observer uploaded, but the hourly in-app timer never ran while the app stayed open", details)
    else:
        s.record(name, "FAIL", "No automatic upload while the app stayed open", details)



def meg82_background(s: Session, bg_minutes: int) -> None:
    # Background: new synthetic data arrives from another app while HealthSync is suspended.
    name = "MEG-82 hourly sync in the background"
    s.actions(["report-state"])
    s.device.background_app()
    backgrounded = now()
    use_shortcut = s.args.log_steps_shortcut and not s.device.simulator
    log(f"HealthSync is in the background; observing for {bg_minutes} minutes…")
    next_log = backgrounded
    end = backgrounded + timedelta(minutes=bg_minutes)
    while now() < end:
        if use_shortcut and now() >= next_log:
            s.run_shortcut(SHORTCUT_LOG_STEPS)
            next_log = now() + timedelta(minutes=20)
        time.sleep(30)
    reopened = now()
    uploads = s.uploads(backgrounded, reopened)
    state = s.report_state()
    wakes = [d for d in diagnostics_since(state, backgrounded)
             if d["kind"] == "sync" and d["app_state"] != "foreground" and d["source"] in ("healthKitObserver", "bgAppRefresh", "periodicTimer")
             and (parse_iso(d["occurred_at"]) or reopened) < reopened]
    details = {"minutes": bg_minutes, "fresh_samples_from_shortcuts": use_shortcut, "uploads": len(uploads),
               "background_wakes": wakes, "scheduled_refresh": state.get("scheduled_background_refresh_at"),
               "schedule_error": state.get("background_schedule_error")}
    if uploads and wakes:
        s.record(name, "PASS", f"{len(wakes)} background wake(s), {len(uploads)} upload(s) without opening the app", details)
    elif wakes and use_shortcut:
        s.record(name, "FAIL", "iOS woke HealthSync after fresh samples, but nothing reached the receiver", details)
    elif wakes:
        s.record(name, "INCONCLUSIVE", f"{len(wakes)} background wake(s); no fresh samples were written while "
                 "backgrounded, so no upload was expected", details)
    else:
        s.record(name, "INCONCLUSIVE", f"No background wake in {bg_minutes} min; iOS does not guarantee hourly delivery", details)


def cleanup(s: Session) -> None:
    removed = s.actions(["remove-fixtures"])[0].get("removed", {})
    s.configure(types="step_count", frequency="manualOnly")
    log(f"Removed fixtures: {removed}. Automatic sync is off. Uninstall HealthSync from the test iPhone to discard "
        "the run's token (the receiver is gone once this script exits).")


# --------------------------------------------------------------------------- main

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["devices", "all", "meg80", "meg81", "meg82", "meg84", "cleanup"],
                        help="all = build, install, setup, MEG-80, MEG-81, MEG-84, MEG-82, cleanup")
    parser.add_argument("--device", help="Test iPhone name or UDID (or HEALTHSYNC_TEST_DEVICE)")
    parser.add_argument("--simulator", help="Dry run on a simulator name or UDID instead of an iPhone")
    parser.add_argument("--team", default=os.environ.get("HEALTHSYNC_TEAM_ID", DEFAULT_TEAM))
    parser.add_argument("--host-ip", help="This Mac's private IPv4 address that the phone can reach")
    parser.add_argument("--phone-ip", help="Only accept requests from this phone address")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--run-dir")
    parser.add_argument("--derived-data")
    parser.add_argument("--skip-build", action="store_true", help="Reuse the last build and installed app")
    parser.add_argument("--skip-setup", action="store_true", help="Consent and initial import already done")
    parser.add_argument("--manual-consent", action="store_true", help="Tap consent prompts yourself")
    parser.add_argument("--no-shortcuts", action="store_true", help="The helper shortcuts are not set up")
    parser.add_argument("--skip-lock-test", action="store_true")
    parser.add_argument("--reuse-shortcuts", action="store_true",
                        help="MEG-81: use the helper shortcuts already on the iPhone instead of creating them")
    parser.add_argument("--background-only", action="store_true", help="MEG-82: run only the background window")
    parser.add_argument("--log-steps-shortcut", action="store_true",
                        help=f"MEG-82: a “{SHORTCUT_LOG_STEPS}” shortcut (Log Health Sample → Steps) exists for fresh background data")
    parser.add_argument("--foreground-minutes", type=int, default=65)
    parser.add_argument("--background-minutes", type=int, default=180)
    parser.add_argument("--timer-seconds", type=int,
                        help="MEG-82 fast mode: shorten the in-app timer (device-check builds only) and test scene transitions")
    parser.add_argument("--yes", action="store_true", help="Answer yes to confirmations (synthetic-only device)")
    args = parser.parse_args()

    if args.command == "devices":
        for device in list_devices():
            print(f"{device.name}\t{device.udid}\t{device.model}\tiOS {device.os_version}")
        return 0
    try:
        session = Session(args)
    except CheckError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    checks = {"meg80": [check_meg80], "meg81": [check_meg81], "meg82": [check_meg82], "meg84": [check_meg84],
              "cleanup": [cleanup], "all": [check_meg80, check_meg81, check_meg84, check_meg82, cleanup]}[args.command]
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
                session.record(check.__name__.replace("check_", "").upper(), "FAIL", str(error).splitlines()[0])
    except CheckError as error:
        session.record("Run", "FAIL", str(error).splitlines()[0])
    except KeyboardInterrupt:
        session.record("Run", "INCONCLUSIVE", "Interrupted by the operator")
    finally:
        session.receiver.shutdown()
        session.write_report()
    print((session.run_dir / "report.md").read_text())
    return 0 if all(r["verdict"] == "PASS" for r in session.results) else 1


if __name__ == "__main__":
    sys.exit(main())
