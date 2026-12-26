#!/usr/bin/env python3
"""Copy the pictures that ScreenGalleryTests drew into one folder, under readable names.

Goal: let a reviewer look at every screen of the app without Xcode.
Method: `xcresulttool export attachments` writes files with random names and a manifest that
holds the names from the tests; copy each picture whose test name has the gallery's form.
"""

from __future__ import annotations

import json
import re
import shutil
import sys
from pathlib import Path

# The gallery names a picture "screen--style"; Xcode adds a counter and a random ID after it.
PICTURE_NAME = re.compile(r"^([a-z0-9-]+--[a-z-]+)_\d+_[0-9A-F-]+\.(jpe?g|png|heic)$", re.I)
PICTURES_COUNT_MAX = 1_000


def collect(source: Path, target: Path) -> int:
    """Copy the pictures from `source` to `target` and return how many there were."""
    target.mkdir(parents=True, exist_ok=True)
    tests = json.loads((source / "manifest.json").read_text(encoding="utf-8"))
    count = 0
    for test in tests:
        for attachment in test.get("attachments", []):
            match = PICTURE_NAME.match(attachment["suggestedHumanReadableName"])
            if match is None:
                continue
            count += 1
            if count > PICTURES_COUNT_MAX:
                raise SystemExit(f"More than {PICTURES_COUNT_MAX} pictures: check the gallery.")
            name = f"{match.group(1)}.{match.group(2).lower()}"
            shutil.copyfile(source / attachment["exportedFileName"], target / name)
    assert count >= 0, "A count is never negative"
    return count


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("Usage: collect_screen_pictures.py ATTACHMENTS_FOLDER TARGET_FOLDER")
    count = collect(Path(sys.argv[1]), Path(sys.argv[2]))
    print(f"Collected {count} pictures.")


if __name__ == "__main__":
    main()
