<!-- PROJECT_ID: psycho-frame | REPO: Psycho-Frame -->
Guardrail (Coding Prompts Only): Every coding or implementation prompt (any prompt that edits files, writes code, or runs builds/tests) must begin with a matching `PROJECT_ID: psycho-frame` on Line 1. If a coding prompt is missing `PROJECT_ID` or it does not match `psycho-frame`, STOP IMMEDIATELY without reading files, editing code, or running commands, and reply ONLY with: `WRONG PROJECT: Prompt targets <X>, but this workspace is psycho-frame.` (Do NOT trigger this guardrail on pure planning, brainstorming, or Q&A prompts.)

# Psycho Frame

@AGENTS.md

## Repository navigation

- Read [`docs/FILE-MAP.md`](docs/FILE-MAP.md) first when locating unfamiliar files, symbols, or boundaries. Skip this step only when the task already gives the exact target file path or a stack trace.
- Prefer `swift-lsp` for symbol search, go-to-definition, references, hover types and diagnostics. Limit text searches to non-Swift files or a cold index.
- Update the relevant map whenever files are created, moved, renamed, deleted, or change primary responsibility. If a map exceeds 100 lines, split out a per-subsystem `FILE-MAP.md` and link it from the root index. Keep every path and entry intact.

Check diagnostics after Swift edits. If SourceKit reports `No such module 'PsychoFrame'` in the harness, its separate package may need an initial build with its own scratch path.

## Verification notes

Follow the verification commands in the contract above. Use a unique scratch directory outside the repo for each build and remove it by exact path when finished.

- Run `ReelEngineTests` only for changes to `Sources/ReelEngine/`. Keep the parallelism limit in the contract when running multiple suites.
- For CLI inspection, run `swift build -c release --scratch-path <dir> --product reelctl`, then `reelctl probe <file> --json` with a temporary `REEL_HOME`.
- For monthly triage, `scripts/upstream-triage.sh [--no-fetch]` supports an offline review.
- Only for requested dependency work, use `scripts/deps.sh && scripts/package-xcframework.sh`. Use `caffeinate -i` for long builds and benchmarks.

## Harness conventions

- Set `REEL_HOME` to a temporary directory and `REEL_NO_UPDATES=1`. Compare `lsappinfo front` before and after a headless launch.
- Keep single-key shortcuts in `PlayerShortcut`. `KeyRouter` handles them before menu equivalents and passes them through to focused text editors. The self-test checks uniqueness.
- Keep clock polling in `ClockReadout` and `Playhead` so each tick updates only the leaf views.

## Additional safeguards

- Never launch GUI apps, trigger permission dialogs, install software or change system or app settings.
- Use generated fixtures only. Avoid personal media, private app data, cloud storage and mounted volumes. `scripts/make-dovi-rpu.c` generates fixtures and must never be linked.
- Delete only by exact absolute path inside `.build/`, `build/`, `vendor/build/`, `vendor/prefix/` or a temporary directory you created with `mktemp`. Never delete relative to a changed working directory.
- Track every process you start by PID and stop only those processes by PID.
- Limit network access to SwiftPM resolution and pinned, SHA-256-verified downloads by `scripts/deps.sh`.
- Never commit `vendor/`, `.build/`, `build/` or the local work log. Push only when asked. Leave FFmpeg and `vendor/PsychoFrameDeps.xcframework` untouched unless explicitly requested.

## Style

Write plainly. Avoid em and en dashes in all text, including output. Keep comments to one or two lines explaining non-obvious constraints. Use Swift Testing with `@Suite struct XTests` and `@Test func descriptiveName()`.
