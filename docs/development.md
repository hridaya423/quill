# Development

Quill builds with Swift 6.2 or later on macOS 26 or later.

## Build and run

```sh
scripts/bundle.sh release
open build/Quill.app
```

## Test

```sh
scripts/test.sh
```

The script runs the app and core test suites with a temporary support folder and a defaults suite named `app.quill.test.<pid>`, deleted when the run ends. Two runs at once do not share state.

| Command | Result |
|---|---|
| `QUILL_CREW=1 scripts/test.sh --filter liveCrewFills` | Sends a live Claude Code and Codex request that fills an outline from a Luma link |
| `cd web && npm ci && node build.mjs` | Builds the CodeMirror editor into `Sources/Quill/Brand/Editor` |
| `scripts/icon.sh` | Renders the mark, the app icon, and the DMG background from `assets/brand` |
| `python3 scripts/palette.py` | Checks APCA contrast and that the app and editor palettes match |
| `python3 scripts/brandcheck.py` | Checks that the website's copies of the mark, wordmark, and colours match the app |
| `scripts/e2e.sh "<request>" [out] [seconds]` | Launches `build/Quill.app` on screen, sends one request, and captures frames of the review. It drives the GUI. |
| `python3 scripts/learning.py [support folder]` | Prints per-day kept, undone, rewritten, and held rates from `turns.jsonl` and `events.jsonl` |
| `python3 scripts/blind.py <run>` | Builds `blind.html`, a blind A/B page, from the `arms.json` a `Live` run writes |

If `swift build` fails on a `metal` path inside `.build`, pass a fresh `--scratch-path "$(mktemp -d)"`.

## Measurement suites

These suites are tools, not tests. They assert nothing and stay off until their variable is set.

| Suite | Turn it on with | What it does |
|---|---|---|
| `Snapshots` | `QUILL_SNAPSHOTS=<dir>` | Renders every app and onboarding state, light and dark, to PNG files |
| `Look` | `QUILL_LOOK=<note>` and `QUILL_SHOTS=<dir>` | Renders one note to PNG, light and dark |
| `Chrome` | `QUILL_DESK=<folder>` and `QUILL_SHOTS=<dir>` | Renders the folder window to PNG |
| `Audit` | `QUILL_AUDIT=<folder>` | Loads every note in a folder and writes what the editor audit finds to JSON lines |
| `Bench` | `QUILL_BENCH=<note>` | Times typing and caret moves in a note |
| `OpenBench` | `QUILL_OPEN_ROOT=<folder>` and `QUILL_OPEN_NOTE=<note>` | Times opening a note |
| `Frames` | `QUILL_FRAMES=1` | Measures frame times while diagrams toggle and scroll |
| `Live` | `QUILL_LIVE=<dir>` and `QUILL_CORPUS=<folder>` | Sends real requests to a co-writer and a plain model and writes `arms.json` and a report |
| `corpusReport` | `QUILL_CORPUS=<folder>` | Prints the voice fingerprint and AI tells of your own writing |
| `Reach` | `QUILL_REACH=claude,codex` | Asks each named co-writer to draft from a folder |

## Release

```sh
scripts/notarize.sh
```

The script signs the app, builds `build/Quill.dmg`, sends the DMG to Apple for notarization, and staples the ticket. It needs a Developer ID Application certificate in the keychain and a `notarytool` keychain profile named `notary`.

## Environment variables

| Variable | Read by | Meaning |
|---|---|---|
| `QUILL_VAULT` | app | The notes folder. Default `~/Quill`. |
| `QUILL_SUPPORT` | app | The support folder. Default `~/Library/Application Support/Quill`. When set, `turns.tsv` goes here too. |
| `QUILL_DEFAULTS` | app | A separate defaults suite |
| `QUILL_API_URL` | app | The URL for the Your API co-writer |
| `QUILL_API_KEY` | app | The key for the Your API co-writer, when the Keychain has none |
| `QUILL_IDENTITY` | `notarize.sh` | The signing identity. Default `Developer ID Application`. |
| `QUILL_NOTARY` | `notarize.sh` | The `notarytool` keychain profile. Default `notary`. |
| `QUILL_AGENT` | `e2e.sh` | The co-writer to use. Default `claude`. |
| `QUILL_MODEL` | `e2e.sh` | The model for that co-writer |
| `QUILL_SNAPSHOTS` | tests | Output folder for `Snapshots` |
| `QUILL_LOOK` | tests | The note `Look` renders |
| `QUILL_SHOTS` | tests | Output folder for `Look` and `Chrome` |
| `QUILL_ROOT` | tests | The folder `Look` resolves links against. Default the note's folder. |
| `QUILL_CARET` | tests | The caret offset `Look` places |
| `QUILL_PAGES` | tests | How many screens `Look` captures. Default 1. |
| `QUILL_DESK` | tests | The folder `Chrome` opens |
| `QUILL_DESK_NOTE` | tests | The note `Chrome` opens. Default the folder's `README.md`. |
| `QUILL_AUDIT` | tests | The folder `Audit` loads |
| `QUILL_AUDIT_OUT` | tests | Where `Audit` writes. Default `audit.jsonl` in the temporary folder. |
| `QUILL_BENCH` | tests | The note `Bench` types into |
| `QUILL_BENCH_OFFSCREEN` | tests | Runs `Bench` in an offscreen window |
| `QUILL_OPEN_ROOT` | tests | The folder `OpenBench` opens |
| `QUILL_OPEN_NOTE` | tests | The note `OpenBench` opens |
| `QUILL_FRAMES` | tests | Turns on `Frames` |
| `QUILL_EXAMPLES` | tests | A folder of Mermaid docs for `Frames` to render |
| `QUILL_ONSCREEN` | tests | Puts test windows on screen instead of offscreen |
| `QUILL_LIVE` | tests | Output folder for `Live` |
| `QUILL_CORPUS` | tests | A folder of your own writing for `Live` and `corpusReport` |
| `QUILL_REACH` | tests | Comma-separated co-writers for `Reach` |
| `QUILL_ARCH` | tests | The co-writer that redraws an architecture diagram |
| `QUILL_ARCH_ROOT` | tests | The repository whose `docs/architecture.md` it redraws |
| `QUILL_CREW` | tests | Turns on the live crew test |
| `QUILL_NET` | tests | A live event page URL to read |
| `QUILL_REGISTRY` | tests | Turns on the live co-writer registry download |

`__QUILL_PATH__` in `Agents.swift` is a marker in shell output, not a variable.

## Where Quill writes

| Place | What it holds |
|---|---|
| The notes folder | Your notes, `Welcome.md`, and `Voice.md`, the voice guide Quill distills from your edits |
| `~/Library/Application Support/Quill/desk` | Each co-writer's working copy of a note |
| `~/Library/Application Support/Quill/brainstorm` | One Brainstorm conversation per note, as JSON |
| `assets` beside a note | Images you paste or drop into that note |
| `~/Library/Application Support/Quill/turns.jsonl` | One line per request: the request, the co-writer, held phrases, and what happened to each edit |
| `~/Library/Application Support/Quill/events.jsonl` | One line per event, such as the first edit or a distill |
| `~/Library/Application Support/Quill/distill` | The working folder for distilling `Voice.md` |
| `~/Library/Application Support/Quill/agents` | Co-writer programs downloaded from the registry |
| `~/Library/Application Support/Quill/Practice` | The practice note from onboarding |
| `~/Library/Logs/Quill/agent.log` | Every message to and from a co-writer program, and its error output. Capped at 5 MB with one rotated file. |
| `~/Library/Logs/Quill/turns.tsv` | One line per request: time, co-writer, total seconds, seconds to the first change, and the request. Capped at 5 MB with one rotated file. |

## Before each release

1. Set the version in `VERSION`. The build number is the commit count.
2. Run `scripts/test.sh`, `python3 scripts/palette.py`, and `python3 scripts/brandcheck.py`.
3. Check each owner's brand terms for every third-party logo listed in `Sources/Quill/Brand/CREDITS.txt`.
4. Run `scripts/notarize.sh`.

## CI

`.github/workflows/ci.yml` runs on every push and pull request. It rebuilds the editor and fails if `Sources/Quill/Brand/Editor` changes, checks and builds the website, runs the palette and brand checks, and runs `scripts/test.sh` on the `macos-26` runner.

## How an edit works

Each co-writer edits a working copy of the note in the support folder. Quill compares the copy with the note and plays each difference into the editor as a pending change. When several co-writers answer, Quill merges their copies line by line before review. When **Prose polish** is on, Quill checks each edit for stock AI phrases and dashes. If it finds one, it asks the co-writer to rewrite once. Brainstorm replies are never checked.

A co-writer can propose new Markdown files. Quill holds each proposal in the window and writes it into the notes folder only after you press **Create file**. It rejects a path that leaves the folder and never overwrites a file.

Design notes are in [`design`](design). Plans are in [`plans`](plans).
