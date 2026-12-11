#!/usr/bin/env python3
"""Check the two mechanical Tiger Style limits across the repository.

Tiger Style (https://tigerstyle.dev) sets two hard physical limits:

- Every line is at most 100 columns, so two copies of a file fit side by side.
- Every function is at most 70 lines, so a function fits on one screen.

This script enforces both for the languages in this repository. It uses only the Python
standard library, because a style checker must not add a dependency to the toolchain.

How functions are found:

- Python: the `ast` module gives exact start and end lines.
- Swift, TypeScript and JavaScript: a brace scanner. It strips comments and string
  literals, finds a line that opens a function, then counts braces until the body closes.
  The scanner is a heuristic, but it errs towards measuring a body as longer, never shorter.

Usage:

    python3 scripts/tiger_style_check.py            # Check every tracked source file.
    python3 scripts/tiger_style_check.py PATH ...   # Check only these files.

The exit status is 0 when every file is within the limits and 1 otherwise.
"""

from __future__ import annotations

import ast
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

LINE_COLUMNS_MAX = 100
FUNCTION_LINES_MAX = 70

# Files are bounded so that a corrupt or generated file cannot stall the check.
FILE_BYTES_MAX = 4 * 1024 * 1024
FILES_COUNT_MAX = 10_000

SOURCE_SUFFIXES = (".py", ".swift", ".ts", ".tsx", ".mjs", ".js")

# Generated or vendored files follow their generator's layout, not ours.
EXCLUDED_PATH_PARTS = (
    "node_modules/",
    "package-lock.json",
    "next-env.d.ts",
    "worker-configuration.d.ts",
    "alembic/versions/",
)

SWIFT_FUNCTION_PATTERN = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|private|fileprivate|internal|open|static|class|final|override|"
    r"mutating|nonisolated|convenience|required|async|@MainActor)\s+)*"
    r"(?:func\s+\w+|init\??|deinit|subscript)\b"
)
SWIFT_COMPUTED_PROPERTY_PATTERN = re.compile(
    r"^\s*(?:(?:public|private|fileprivate|internal|static|override|nonisolated)\s+)*"
    r"var\s+\w+\s*:[^=]*\{\s*$"
)
SCRIPT_FUNCTION_PATTERN = re.compile(
    r"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\b"
    r"|^\s*(?:export\s+)?(?:const|let)\s+\w+\s*=\s*(?:async\s+)?(?:\([^)]*\)|\w+)\s*(?::[^=]+)?=>"
    r"|^\s*(?:public\s+|private\s+|protected\s+|static\s+|async\s+)*"
    r"(?!if\b|for\b|while\b|switch\b|catch\b|return\b)\w+\s*\([^;]*\)\s*(?::[^{;]+)?\{\s*$"
)


@dataclass(frozen=True)
class Violation:
    path: str
    line_number: int
    message: str


def main() -> int:
    arguments = sys.argv[1:]
    if len(arguments) > 0:
        paths = [Path(argument) for argument in arguments]
    else:
        paths = tracked_source_paths()
    assert len(paths) <= FILES_COUNT_MAX, "too many files to check"

    violations: list[Violation] = []
    for path in paths:
        violations.extend(check_path(path))

    for violation in violations:
        print(f"{violation.path}:{violation.line_number}: {violation.message}")
    if len(violations) == 0:
        print(f"Checked {len(paths)} files: all within Tiger Style limits.")
        return 0
    print(f"Checked {len(paths)} files: {len(violations)} violations.")
    return 1


def tracked_source_paths() -> list[Path]:
    completed = subprocess.run(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    paths: list[Path] = []
    for name in completed.stdout.splitlines():
        if not name.endswith(SOURCE_SUFFIXES):
            continue
        if any(part in name for part in EXCLUDED_PATH_PARTS):
            continue
        paths.append(Path(name))
    return paths


def check_path(path: Path) -> list[Violation]:
    size_bytes = path.stat().st_size
    if size_bytes > FILE_BYTES_MAX:
        return [Violation(str(path), 1, f"file is {size_bytes} bytes, above {FILE_BYTES_MAX}")]

    text = path.read_text(encoding="utf-8")
    lines = text.splitlines()
    violations = check_line_lengths(str(path), lines)
    if path.suffix == ".py":
        violations.extend(check_python_functions(str(path), text))
    else:
        violations.extend(check_brace_functions(str(path), lines, path.suffix))
    return violations


def check_line_lengths(path: str, lines: list[str]) -> list[Violation]:
    violations: list[Violation] = []
    for index, line in enumerate(lines):
        columns = len(line.rstrip("\n"))
        if columns > LINE_COLUMNS_MAX:
            message = f"line is {columns} columns, above {LINE_COLUMNS_MAX}"
            violations.append(Violation(path, index + 1, message))
    return violations


def check_python_functions(path: str, text: str) -> list[Violation]:
    violations: list[Violation] = []
    tree = ast.parse(text, filename=path)
    for node in ast.walk(tree):
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            continue
        assert node.end_lineno is not None
        function_lines = node.end_lineno - node.lineno + 1
        if function_lines > FUNCTION_LINES_MAX:
            message = f"function {node.name} is {function_lines} lines, above {FUNCTION_LINES_MAX}"
            violations.append(Violation(path, node.lineno, message))
    return violations


def check_brace_functions(path: str, lines: list[str], suffix: str) -> list[Violation]:
    code_lines = strip_comments_and_strings(lines)
    assert len(code_lines) == len(lines)

    violations: list[Violation] = []
    for index, code_line in enumerate(code_lines):
        if not opens_function(code_line, suffix):
            continue
        end_index = function_end_index(code_lines, index)
        if end_index is None:
            continue
        function_lines = end_index - index + 1
        if function_lines > FUNCTION_LINES_MAX:
            name = code_line.strip()[:60]
            message = f"function `{name}` is {function_lines} lines, above {FUNCTION_LINES_MAX}"
            violations.append(Violation(path, index + 1, message))
    return violations


def opens_function(code_line: str, suffix: str) -> bool:
    if suffix == ".swift":
        if SWIFT_FUNCTION_PATTERN.match(code_line):
            return True
        return SWIFT_COMPUTED_PROPERTY_PATTERN.match(code_line) is not None
    return SCRIPT_FUNCTION_PATTERN.match(code_line) is not None


def function_end_index(code_lines: list[str], start_index: int) -> int | None:
    """Return the index of the line that closes the body opened at or after start_index."""
    depth = 0
    opened = False
    # A signature never spans more than this many lines before its body opens.
    signature_lines_max = 12
    for index in range(start_index, len(code_lines)):
        for character in code_lines[index]:
            if character == "{":
                depth += 1
                opened = True
            elif character == "}":
                depth -= 1
        if opened:
            if depth <= 0:
                return index
        else:
            if index - start_index >= signature_lines_max:
                return None
            if code_lines[index].rstrip().endswith(";"):
                return None
    return None


def strip_comments_and_strings(lines: list[str]) -> list[str]:
    """Blank out comments and string literals so that their braces are not counted."""
    stripped: list[str] = []
    in_block_comment = False
    in_multiline_string = False
    for line in lines:
        output: list[str] = []
        index = 0
        while index < len(line):
            if in_block_comment:
                if line.startswith("*/", index):
                    in_block_comment = False
                    index += 2
                else:
                    index += 1
                continue
            if in_multiline_string:
                if line.startswith('"""', index):
                    in_multiline_string = False
                    index += 3
                else:
                    index += 1
                continue
            if line.startswith("//", index):
                break
            if line.startswith("/*", index):
                in_block_comment = True
                index += 2
                continue
            if line.startswith('"""', index):
                in_multiline_string = True
                index += 3
                continue
            character = line[index]
            if character in "\"'`":
                index = skip_string_literal(line, index)
                output.append('""')
                continue
            output.append(character)
            index += 1
        stripped.append("".join(output))
    return stripped


def skip_string_literal(line: str, start_index: int) -> int:
    quote = line[start_index]
    index = start_index + 1
    while index < len(line):
        if line[index] == "\\":
            index += 2
            continue
        if line[index] == quote:
            return index + 1
        index += 1
    # An unterminated literal on this line (such as a template literal) ends the scan here.
    return len(line)


if __name__ == "__main__":
    sys.exit(main())
