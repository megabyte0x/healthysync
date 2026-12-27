#!/usr/bin/env python3
"""Check that no Shortcuts text names an Apple product.

App Store Connect refuses an upload with error 90626, "Invalid Siri Support", when a text that
Xcode extracts from an App Intent contains a word such as "iphone". The refusal comes only after
a full store build, so this script looks for those words in the source first.

Apple publishes no list of the words. "iphone" is the one it refused here; the others are its
own product names, kept out to be safe. "HealthKit" is allowed: the refused build had it too, and
Apple's error named only "iphone".

It reads every tracked Swift file that imports AppIntents and checks the string literals of
titles, descriptions, parameters, display names, phrases and summaries. Messages made while an
intent runs, such as dialogs and errors, aren't extracted, so they may name the iPhone.

Usage:

    python3 scripts/app_intent_words_check.py            # Check every tracked Swift file.
    python3 scripts/app_intent_words_check.py PATH ...   # Check only these files.

The exit status is 0 when no text names a product and 1 otherwise.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

PRODUCT_WORDS = (
    "apple", "siri", "iphone", "ipad", "ipod", "imac", "macbook", "mac", "homepod", "airpods",
    "ios", "ipados", "macos", "watchos",
)
PRODUCT_PATTERN = re.compile(rf"\b(?:{'|'.join(PRODUCT_WORDS)})(?:s|es)?\b", re.IGNORECASE)

IMPORT_PATTERN = re.compile(r"^\s*(?:@\w+\s+)?import\s+AppIntents\b", re.MULTILINE)
# Each match ends where the text, or the list or call that holds the texts, begins.
TEXT_START_PATTERN = re.compile(
    r"\b(?:LocalizedStringResource|DisplayRepresentation|TypeDisplayRepresentation)\]?\s*=\s*"
    r"|(?:@Parameter|\b(?:IntentDescription|AppShortcut|Summary|"
    r"DisplayRepresentation|TypeDisplayRepresentation))\s*(?=\()"
)


def main() -> int:
    paths = [Path(argument) for argument in sys.argv[1:]] or tracked_swift_files()
    texts_count = 0
    violations: list[str] = []
    for path in paths:
        source = path.read_text(encoding="utf-8")
        for line_number, text in intent_texts(source):
            texts_count += 1
            for match in PRODUCT_PATTERN.finditer(text):
                violations.append(f"{path}:{line_number}: \"{match.group()}\" in \"{text}\"")
    for violation in violations:
        print(violation)
    if violations:
        print("Apple refuses these words in Shortcuts texts. Write \"device\" instead.")
        return 1
    if texts_count == 0:
        # The app has Shortcuts, so finding none means this script no longer reads them.
        print("No Shortcuts texts found.")
        return 1
    print(f"Checked {texts_count} Shortcuts texts.")
    return 0


def tracked_swift_files() -> list[Path]:
    result = subprocess.run(
        ["git", "ls-files", "-z", "--", "HealthSync/*.swift"],
        check=True, capture_output=True, text=True,
    )
    return [Path(name) for name in result.stdout.split("\0") if name]


def intent_texts(source: str) -> list[tuple[int, str]]:
    """The line number and value of every string literal that Xcode extracts, in file order."""
    if not IMPORT_PATTERN.search(source):
        return []
    texts: dict[int, str] = {}
    for match in TEXT_START_PATTERN.finditer(source):
        texts.update(literals_from(source, match.end()))
    return [(source.count("\n", 0, start) + 1, texts[start]) for start in sorted(texts)]


def literals_from(source: str, start: int) -> dict[int, str]:
    """The literals of one expression: a single literal, or all within its outer brackets."""
    literals: dict[int, str] = {}
    depth = 0
    position = start
    while position < len(source):
        character = source[position]
        if source.startswith("//", position):
            line_end = source.find("\n", position)
            position = len(source) if line_end < 0 else line_end
            continue
        if character == '"':
            end, literals[position] = read_literal(source, position)
            position = end
        elif character in "()[]":
            depth += 1 if character in "([" else -1
            position += 1
        else:
            position += 1
            # Text before the literal or bracket, such as a type name, stays on its line.
            if depth > 0 or character != "\n":
                continue
        if depth <= 0:
            break
    return literals


def read_literal(source: str, start: int) -> tuple[int, str]:
    """The position after the literal that starts here, and its text on one line."""
    quote = '"""' if source.startswith('"""', start) else '"'
    position = start + len(quote)
    while position < len(source) and not source.startswith(quote, position):
        position += 2 if source[position] == "\\" else 1
    text = source[start + len(quote):position].replace("\\\n", "")
    return position + len(quote), " ".join(text.split())


if __name__ == "__main__":
    sys.exit(main())
