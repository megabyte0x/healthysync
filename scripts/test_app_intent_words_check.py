"""Tests for the check that keeps Apple's product names out of Shortcuts texts."""

import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import app_intent_words_check as check  # noqa: E402

REFUSED_DESCRIPTION = '''import AppIntents
struct A: AppIntent {
    static var title: LocalizedStringResource = "Sync Now"
    static var description = IntentDescription(
        """
        Sync new health data. While your iPhone is locked, HealthSync sends \\
        uploads that are waiting.
        """
    )
}
'''


def run(monkeypatch: pytest.MonkeyPatch, tmp_path: Path, source: str) -> int:
    path = tmp_path / "Intent.swift"
    path.write_text(source, encoding="utf-8")
    monkeypatch.setattr(sys, "argv", ["app_intent_words_check.py", str(path)])
    return check.main()


def test_refuses_the_description_that_apple_refused(monkeypatch, tmp_path, capsys):
    assert run(monkeypatch, tmp_path, REFUSED_DESCRIPTION) == 1
    output = capsys.readouterr().out
    assert 'Intent.swift:5: "iPhone"' in output


def test_accepts_the_same_text_about_a_device(monkeypatch, tmp_path):
    source = REFUSED_DESCRIPTION.replace("iPhone", "device")
    assert run(monkeypatch, tmp_path, source) == 0


@pytest.mark.parametrize("declaration", [
    'static var title: LocalizedStringResource = "Sync my iPad"',
    '@Parameter(title: "Metrics", description: "From your Mac") var metrics: [Metric]',
    'static var typeDisplayRepresentation: TypeDisplayRepresentation = "Apple Metric"',
    'static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Siri Metric")',
    'static var all: [Metric: DisplayRepresentation] = [\n    .a: "Steps",\n    .b: "iPhones"\n]',
    'AppShortcut(\n intent: A(),\n phrases: ["Sync with \\(.applicationName)", "Ask Siri"],\n)',
    'static var parameterSummary: some ParameterSummary { Summary("Read \\(\\.$a) on iPhone") }',
])
def test_reads_every_kind_of_text(monkeypatch, tmp_path, declaration):
    assert run(monkeypatch, tmp_path, f"import AppIntents\n{declaration}\n") == 1


def test_ignores_comments_and_messages_made_while_running(monkeypatch, tmp_path):
    source = (
        "import AppIntents\n"
        '// The iPhone must be unlocked.\n'
        'static var title: LocalizedStringResource = "Machine status" // iPhone\n'
        'let source = "Apple Health"\n'
        'case .locked: "Unlock your iPhone to read the last sync status."\n'
    )
    assert run(monkeypatch, tmp_path, source) == 0


def test_fails_when_it_finds_no_texts(monkeypatch, tmp_path):
    assert run(monkeypatch, tmp_path, 'import SwiftUI\nText("iPhone")\n') == 1


def test_reads_the_app_itself():
    root = Path(__file__).resolve().parent.parent
    source = (root / "HealthSync/SyncNowIntent.swift").read_text(encoding="utf-8")
    texts = [text for _, text in check.intent_texts(source)]
    assert "Sync Now in Background" in texts
    assert any(text.startswith("Sync new health data in the background.") for text in texts)
    assert r"Sync in the background with \(.applicationName)" in texts
