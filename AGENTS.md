# Quill

Quill is a native Mac Markdown editor. Co-writers edit the writer's draft in place, and the writer keeps or reverts each change.

## Build and test

```sh
scripts/bundle.sh release
scripts/test.sh
python3 scripts/palette.py
python3 scripts/brandcheck.py
```

`scripts/test.sh` sets `QUILL_DEFAULTS` and `QUILL_SUPPORT` so tests never touch your defaults or support folder. Each run gets its own defaults suite, `app.quill.test.<pid>`, so runs can overlap. Set `QUILL_VAULT` to keep a run out of `~/Quill`. If `swift build` fails on a `metal` path inside `.build`, pass `--scratch-path "$(mktemp -d)"`.

## Rules

- `Sources/Quill/Brand/Editor/` is generated from `web/`. After any change in `web/`, run `cd web && npm ci && npm run typecheck && node build.mjs` and commit the rebuilt files with the source.
- Write no code comments.
- Verify visual changes with the `Snapshots` render: `QUILL_SNAPSHOTS=<dir> scripts/test.sh --filter Snapshots`, then look at the PNG files.

## Where intent lives

`progress.md` records what was built and why. `docs/design/review.md` records design decisions. `plans/` holds the open plans. `docs/development.md` lists every variable, tool, and file Quill writes.
