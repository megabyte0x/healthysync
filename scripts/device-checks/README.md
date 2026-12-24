# HealthSync physical-iPhone release checks

`healthsync_device_checks.py` runs the release gates still open in Linear on a connected test iPhone:

| Command | Linear | What it proves |
|---|---|---|
| `meg80` | MEG-80 | **Get Daily Health Statistics** returns HealthKit's merged day totals. It excludes samples that end after the read cutoff, splits samples that cross midnight, and leaves upload state unchanged. |
| `meg81` | MEG-81, MEG-155 | Running **Sync Now in Background** from Shortcuts uploads without opening the app, and **Get Last Sync Status** returns the last finished sync. On a locked iPhone, the action runs without authentication, reads no new Apple Health data, and records the run; the new sample uploads after unlock (guided step). |
| `meg84` | MEG-84 | With routes off, the export has one workout and no route. With routes on, it sends one route with 4 synthetic points. Cleanup removes the fixture. |
| `meg82` | MEG-82 | With the app left open, the hourly in-app timer runs and automatic upload works. With the app in the background, iOS wakes it and fresh samples upload. `--timer-seconds 120` is a fast mode: it shortens the timer (device-check builds only) and toggles the app between background and foreground to verify that scene transitions no longer postpone the timer. |
| `all` | all | Build, install, setup, then `meg80`, `meg81`, `meg84`, `meg82` (about 4–5 hours), then cleanup. |

The script builds a **device-check variant**: Release configuration plus the Swift condition
`HEALTHSYNC_DEVICE_CHECKS`, which compiles in `HealthSync/DeviceCheckHooks.swift`. App Store and
TestFlight builds never set that condition. The script launches the app with `HEALTHSYNC_DC_*`
environment actions, and the app posts sanitized results to a receiver on this Mac. The receiver
accepts only private-network peers, requires a per-run 32-byte token, and logs **counts only**.

## Requirements

- A dedicated test iPhone with **synthetic-only** HealthKit data: no personal Health data, iCloud Health
  or Apple Watch feed. Developer Mode on, this Mac trusted, unlocked, on the same private Wi-Fi as the Mac.
- Xcode signed in to the team (default `9UR77TD484`; override with `--team`).
- Allow incoming connections for Python if the macOS firewall asks.

## One-time phone setup

1. **Auto-Lock → Never**, plug in power, Low Power Mode off, Background App Refresh on.
2. Siri enabled (only for the locked-device step of `meg81`).
3. Nothing to create by hand: `meg81` builds the two helper shortcuts (**HealthSync DC Background Sync**
   → *Sync Now in Background*, **HealthSync DC Last Status** → *Get Last Sync Status*) by driving the
   Shortcuts app with `DeviceCheckShortcutsUITests`, and skips any that already exist. In device-check
   builds the two intents report their outcome and HealthSync's foreground/background state to the receiver.
   Set `HEALTHSYNC_DC_SHORTCUTS_DEBUG=1` to save the Shortcuts element tree and screenshots per step.
4. Optional, for fresh data during MEG-82's background window: a **HealthSync DC Log Steps** shortcut
   (*Log Health Sample* → Steps), then pass `--log-steps-shortcut`.

## Usage

```bash
python3 scripts/device-checks/healthsync_device_checks.py devices          # connected iPhones
python3 scripts/device-checks/healthsync_device_checks.py all --device iphone13
python3 scripts/device-checks/healthsync_device_checks.py meg84 --device iphone13 --skip-build --skip-setup
python3 scripts/device-checks/healthsync_device_checks.py meg80 --simulator "iPhone 17 Pro" --yes  # dry run
```

The first run taps the HealthKit sheet ("Turn On All", "Allow") and the Local Network alert through
`DeviceCheckConsentUITests`. Use `--manual-consent` to tap them yourself. Later runs can use
`--skip-build --skip-setup`. Useful options: `--phone-ip` (accept only that peer), `--host-ip`,
`--foreground-minutes` (default 65), `--background-minutes` (default 180), `--skip-lock-test`,
`--yes` (non-interactive; skips operator-only steps).

Each run writes `.build/device-checks/runs/<timestamp>/report.md`, `summary.json`, per-action app
results and `receiver-events.jsonl`. The exit code is 0 only if every check passed.

## Verdicts and limits

- **PASS / FAIL / INCONCLUSIVE** follow each Linear issue's criteria. A missing prerequisite
  (isolation, permission, reachability or an operator step) is INCONCLUSIVE, never PASS.
- iOS decides when background work runs. A MEG-82 background window with no wake is INCONCLUSIVE, not
  FAIL. Hourly delivery is never guaranteed.
- The phone stays unlocked during MEG-82, so HealthKit data is readable. Locked behavior is covered
  only by the guided MEG-155 step of `meg81`.
- `cleanup` removes the tagged fixtures and turns automatic sync off. Uninstall HealthSync afterwards
  to discard the run's token.
