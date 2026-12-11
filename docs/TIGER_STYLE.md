# Tiger Style in HealthSync

HealthSync follows [Tiger Style](https://tigerstyle.dev), the engineering style that
TigerBeetle wrote down in
[`docs/TIGER_STYLE.md`](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md).
Its design goals are safety, performance and developer experience, in that order.

Tiger Style was written for Zig. HealthSync is written in Swift (the iOS app), Python (the
self-hosted API), TypeScript (the hosted Cloudflare API and the website) and JavaScript (release
scripts). This document says how each rule applies here, and why, where a rule has to be adapted.
Read the original first: this document only records the decisions that the original leaves open.

## The rules we enforce mechanically

`scripts/tiger_style_check.py` checks every tracked source file and fails when either limit is
broken. It uses only the Python standard library.

```bash
python3 scripts/tiger_style_check.py
```

- **Lines are at most 100 columns.** Two copies of a file then fit side by side, and nothing hides
  behind a horizontal scroll bar.
- **Functions are at most 70 lines.** A function then fits on one screen. Split long functions so
  that the parent keeps the control flow (`if`, `switch`, loops) and the state, and the helpers
  compute values without branching on the caller's state: "push `if`s up and `for`s down".
  A SwiftUI `body` or a React component counts as a function, so large screens are built from
  named sections.

Generated or historical files are excluded: Alembic revisions and D1 migrations are applied
history, `package-lock.json` is generated, and `*.d.ts` files come from tools.

## Safety

### Assertions

Assertions detect programmer errors. Operating errors are expected and must be handled: a denied
HealthKit read, an offline network, a full disk, a `401` from a backend or malformed JSON from a
client. Never assert on data that crossed a trust boundary. Validate it and return an error.

Assert arguments, return values, preconditions, postconditions and invariants that our own code
guarantees. Aim for an average of at least two assertions per function in logic code. Pair
assertions: check a property where data is produced and again where it is consumed, for example
before a batch is written to SQLite and after it is read back. Split compound assertions into one
assertion per condition, so that a failure names the exact condition.

| Language | Assertion | Why |
| --- | --- | --- |
| Swift | `precondition(condition, "message")` | Stays on in Release builds. Tiger Style crashes on corrupt state rather than continuing with it. Use only where every caller in this repository provably satisfies the condition. |
| Swift | `assert(condition, "message")` | Runs in Debug builds and in tests. Use for expectations that depend on runtime state we cannot prove for every input, so that the test suite catches a violation without crashing an App Store build. |
| Swift | `assertionFailure("message")` | Marks a branch that must be unreachable, after the code has already handled it safely. |
| Python | `assert condition, "message"` | The API never runs with `python -O`, so assertions stay on in production. Do not add `-O`. |
| TypeScript | `assert(condition, "message")` from the package's `assert.ts` | Throws an `AssertionError`, which the Worker turns into a `500` without leaking state. |

Assert compile-time relationships between constants where the language allows it, for example
that a page size is at most the batch size it fills. Python and TypeScript check these at module
load; Swift checks them in a `static let` initializer or a test.

### Limits

Put a limit on everything. Every loop over external data, every queue, every retry, every page and
every request body has a named upper bound. Name limits with the unit or qualifier last:
`batchCountMax`, `routePointsMax`, `requestBytesMax`, `TIMEOUT_SECONDS`. When a loop reaches its
bound, treat that as an operating error and stop, rather than spinning or growing without end.

A loop that is meant to run until cancelled, such as a background scheduler, says so in a comment
and asserts it.

### Control flow

- No recursion, so that every execution that should be bounded is bounded.
- Split compound boolean conditions into nested `if`/`else` so that every case is visible.
  Consider whether each `if` needs an `else` that handles or asserts the negative space.
- State invariants positively: `if index < count` rather than `if index >= count`.
- Use braces on every `if` that does not fit on one line.
- Handle every error. Do not discard a `throws`, a rejected promise or an exception silently.
  Where an error is deliberately ignored, say why in a comment.
- Pass options explicitly to library calls whose defaults matter, such as encoders, decoders,
  timeouts, cache policies and SQL isolation, so that a library changing its defaults cannot
  change our behaviour.

### Memory

Tiger Style allocates all memory at startup. Swift, Python and JavaScript manage memory for us,
so we cannot follow that rule literally. We follow its intent instead: every collection that can
grow with input has a fixed maximum size, buffers are sized up front with `reserveCapacity` where
the final size is known, and no cache grows without bound.

### Dependencies

Tiger Style has a zero dependencies policy. HealthSync keeps the dependencies it already has,
because removing FastAPI, SQLAlchemy, Next.js or Wrangler would be a different product, not a
change of style. We add no new dependencies, and new tooling uses the standard library.

## Performance

The app already separates the control plane from the data plane: HealthKit reads produce batches,
batches are queued durably in SQLite, and the upload loop sends whole batches. Keep it that way.
Do not upload in direct reaction to a HealthKit callback. Record that work is needed, and let the
sync engine run at its own pace and batch.

## Developer experience

### Naming

Tiger Style uses `snake_case` because that is the Zig convention. We keep each language's own
convention instead: `camelCase` members and `PascalCase` types in Swift and TypeScript, and
`snake_case` in Python. Swift's API design guidelines, SwiftUI, `Codable` and the TypeScript
ecosystem all expect their own casing, and mixing conventions within one language would cost more
clarity than it buys. Everything else about names applies:

- Get the nouns and verbs right. Prefer nouns that can be used in documentation as they are.
- Do not abbreviate, except for loop indexes in tight numeric code. Write `configuration`, not
  `config`, in new names.
- Put units and qualifiers last, most significant word first: `timeoutSeconds`,
  `uploadAttemptsMax`, `latency_ms_max`.
- Prefer related names of the same length, such as `source` and `target`.
- Prefix a helper with the name of the function it serves, such as `run` and `runUploadPhase`.
- Callbacks and completion handlers go last.
- Order matters: the most important declaration goes first in a file.

Names that are part of a contract do not change, because renaming them would break installed apps
and existing data: JSON keys, URL paths, HTTP headers, SQL tables and columns, environment
variables, UserDefaults and Keychain keys, App Intents identifiers and accessibility identifiers
used by UI tests.

### Comments

Comments are sentences that start with a capital letter and end with a full stop. Say why, not
what. Describe the goal and method at the top of each test.

### Commits

Write commit messages that say what changed and why, because the pull request description is not
stored in `git blame`.
