<!-- PROJECT_ID: psycho-frame | REPO: Psycho-Frame -->
Guardrail: Every prompt must begin with a matching `PROJECT_ID: psycho-frame` on Line 1. If `PROJECT_ID` is missing or does not match `psycho-frame`, STOP IMMEDIATELY without reading files, editing code, or running commands, and reply ONLY with: `WRONG PROJECT: Prompt targets <X>, but this workspace is psycho-frame.`

# Psycho Frame

Library-only Swift package (`PsychoFrame`, plus the `ReelCore` and `ReelEngine` libraries) for
frame-accurate video inspection on macOS 27+ (arm64, Swift 6 mode). It is a detached fork of
`sdusteric/reel`: FFmpeg demux and decode, VideoToolbox into `AVSampleBufferDisplayLayer`,
`AVSampleBufferRenderSynchronizer` as the clock. The contract and the file map load with this file:

@AGENTS.md
@docs/FILE-MAP.md

Deeper docs: `docs/ARCHITECTURE.md`, `docs/INTEGRATION.md`, `docs/UPSTREAM_SYNC.md`, `docs/RELEASING.md`.

## Navigate by symbol, not by grep

- Use `swift-lsp` first: workspace symbol search, go-to-definition, find references, hover types
  and per-file diagnostics. It is exact across the ~290 tracked Swift files and far cheaper than broad greps.
- Start from `docs/FILE-MAP.md` to find the owning file, then follow symbols from there.
- Use `rg` only for non-Swift text (scripts, docs, plists, workflows) or while the index is cold.
- Check LSP diagnostics after each edit before paying for a full `swift build`.
- SourceKit reports `No such module 'PsychoFrame'` in the harness until that package has been built
  once with its own scratch path; build it to warm the index rather than chasing the message.

## Commands

```sh
swift package dump-package                     # library-only manifest, no unsafeFlags, no harness
swift build --scratch-path "$TMPDIR/psycho-frame-<task>" --target PsychoFrame
SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8 REEL_NO_UPDATES=1 REEL_HOME="$(mktemp -d)" \
  swift test --scratch-path "$TMPDIR/psycho-frame-<task>" --filter PsychoFrameTests
swiftlint lint --strict
swiftlint lint --strict --config Examples/PsychoFrameHarness/.swiftlint.yml   # root plus harness
swift build --package-path Examples/PsychoFrameHarness --scratch-path "$TMPDIR/psycho-frame-<task>-harness"
scripts/package-harness-app.sh                 # build/PsychoFrameHarness.app (release; --debug is faster)
scripts/upstream-triage.sh [--no-fetch]        # monthly sdusteric/reel review and merge gate
scripts/deps.sh && scripts/package-xcframework.sh   # dependency work only (slow, use caffeinate -i)
```

- Run ReelEngineTests (349 upstream tests) only when a change touches `Sources/ReelEngine`.
- Several agents may build at once. Always pass your own `--scratch-path` outside the repo and
  delete it by its exact path when done.
- `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8` keeps decode tests from starving the async
  timing tests; set it whenever more than one suite runs.
- `reelctl` stays in the manifest as the headless upstream CLI:
  `swift build -c release --scratch-path <dir> --product reelctl`, then `reelctl probe <file> --json`
  with `REEL_HOME` set to a temp dir.
- Use `caffeinate -i` for long runs (deps, release builds, benches).

## Harness (testing and inspection only)

- `Examples/PsychoFrameHarness` is its own package. The root `Package.swift` never references it.
- Modes: `--self-test` and `--smoke-test <media>` (headless, silent, exit 0 on pass),
  `--snapshot <dir>` (offscreen dark PNGs of each inspector tab), no arguments for the window.
- Agents review UI through `--snapshot` only. Liquid Glass is flattened there on purpose
  (`HarnessGlass` swaps in a flat fill), so judge layout from snapshots, not glass pixels.
- Single-key shortcuts live in `PlayerShortcut`. `KeyRouter` handles them before menu key
  equivalents and hands them to a focused text editor untouched; the self-test checks uniqueness.
- Clock-driven views (`ClockReadout`, `Playhead`) are leaves that own their polling. Never read the
  clock in a parent body, or the stage and viewport re-render on every tick.

## Safety rules (this is the user's real Mac)

1. Never show a window, take focus or trigger a permission dialog. Never run `open` or osascript,
   never launch GUI apps. The harness runs only in its headless modes, always with `REEL_HOME` set
   to a temp dir and `REEL_NO_UPDATES=1`. Compare `lsappinfo front` before and after a launch.
2. Never make a sound. Never set `REEL_ALLOW_AUDIO=1`. No afplay, no say.
3. Never read the user's media or private folders (~/Downloads, ~/Desktop, ~/Movies, ~/Documents
   outside this repo, /Volumes, ~/Library/Containers, Mail, Messages, Safari, iCloud Drive). Media
   comes from generated fixtures (`scripts/fixtures.sh`, harness `Fixtures`, `SyntheticDVDFixture`).
4. Never `rm -rf` with wildcards, relative paths or after `cd`. Delete only exact absolute paths
   inside `.build`, `build/`, `vendor/build`, `vendor/prefix` or a dir you created with `mktemp`.
5. Track every process you start by PID and stop it by PID. Never kill or signal anything else.
6. No network except `scripts/deps.sh` (pinned, sha256-verified tarballs) and SwiftPM resolution.
   No `URLSession`, `NWConnection` or `import Network` in `Sources/` (swiftlint enforces it).
7. Install nothing and change no system or app settings (no `defaults write`, no `lsregister`).
8. Never commit `vendor/`, `.build/`, `build/` or `/.llm-work-log.md`, and never push unless asked.
   Do not rebuild FFmpeg or touch `vendor/PsychoFrameDeps.xcframework` unless the task says so.
9. FFmpeg builds only as the `gpl` (default) or `lgpl` flavor. Never `--enable-nonfree`, never
   bundle `libdvdcss`, and never let Swift see Homebrew's FFmpeg headers (different struct layout,
   SIGBUS). `scripts/make-dovi-rpu.c` is a fixture generator and is never linked.

## Style

- No em dashes or en dashes anywhere: code, comments, strings, docs, output. Use commas, colons,
  parentheses or separate sentences. Write plainly, without figurative or rhetorical prose.
- Comments only for the non-obvious (a constraint, a gotcha, a why), one or two lines.
- No `try!` in `Sources/`; no `try?` in `Sources/ReelCore/*Store*.swift` (swiftlint enforces both).
- `@unchecked Sendable` only for the documented interop boxes listed in `AGENTS.md`.
- Swift 6 language mode, Swift Testing (`@Suite struct XTests`, `@Test func descriptiveName()`).
- Keep upstream files byte-stable outside a minimal seam; new behavior goes in `Sources/PsychoFrame`
  or an additive `+Feature.swift` extension file.
