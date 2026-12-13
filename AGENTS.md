# AGENTS.md (Psycho Frame Execution Contract)

This file is the repo-level execution contract for agents working in `MobiusGT/Psycho-Frame`.

## 1. Platform and Build Floor

- **OS and Architecture:** macOS 27+ (`platforms: [.macOS(.v27)]`), Apple Silicon (`arm64`) only.
- **Language Mode:** Swift 6 strict concurrency (`swiftLanguageModes: [.v6]`) with zero compiler warnings on Psycho Frame targets.
- **Distribution Model:** Ad-hoc unsigned FOSS, **library-only Swift Package** (`PsychoFrame` product, plus optional `ReelCore`/`ReelEngine` libraries). Keep only a minimal local headless verification harness (`reelctl` executable target and Swift Testing suites). Do not ship or pull in `Sparkle`, `ReelUI`, or the standalone `Reel` macOS `.app` target.
- **Concurrency Hygiene:** Prefer actors, `Sendable` value types, and structured concurrency (`withTaskGroup`). Avoid `@unchecked Sendable` except for tightly documented C/CoreMedia interop boxes (such as `CMReadySampleBuffer` or `CVReadOnlyPixelBuffer` wrappers).

## 2. Strict Additive Boundary (Upstream Maintainability)

Psycho Frame is a detached fork of `sdusteric/reel` maintained via Path-Filtered AI Triage Sync (see `docs/UPSTREAM_SYNC.md`).

- **Keep upstream edits minimal and surgical:** Only touch files in `Sources/ReelCore/`, `Sources/ReelEngine/`, or `Sources/CReelDeps/` to add small visibility adjustments or clean hook seams.
- **Isolate all Psycho Frame code:** Place new public types, controllers, utilities, and views in `Sources/PsychoFrame/`, or in separate additive extension files (for example `ReelEngine+<Feature>.swift` or `PlaybackEngine+<Feature>.swift`).
- **Preserve upstream history:** Do not refactor or reformat unrelated upstream code, and do not run raw `git merge upstream/main`.

## 3. Opt-In Modularity (Zero-Cost When Disabled)

Every bespoke Psycho Frame capability MUST be gated through `PsychoFrameConfiguration` and default to disabled with **zero runtime cost** when off (no background tasks, timers, buffer retention, extra decode passes, or pixel conversions):

1. Memory-capped GOP ring buffer
2. Zero-copy YCbCr `CVPixelBuffer` frame tap
3. Raw interlaced software decode
4. In-memory `libass` hot-reload
5. External audio sync
6. `VIDEO_TS` catalog
7. Pipeline telemetry
8. Exact-PTS audio peaks
9. Background keyframe thumbnail strip
10. Headless luma frame checksum

## 4. Dependency and Licensing Contract

- **Static Vendor Packaging:** Package static `arm64` vendor dependencies into `PsychoFrameDeps.xcframework` (replacing local `vendor/prefix` and `.unsafeFlags` in M1).
- **Never import Homebrew FFmpeg headers:** Swift's Clang importer must only see the repo's vendored headers. Homebrew FFmpeg headers have a different struct layout and cause runtime `SIGBUS`.
- **GPL/LGPL Build-Flavor Seam:** v1 builds GPL-3.0 FFmpeg (`--enable-gpl --enable-version3` with `libdvdread` and `libdvdnav` for `VIDEO_TS`) behind an explicit build-flavor seam (`gpl` vs. `lgpl`) so a future dual LGPL/GPL (`Option C`) release can omit GPL-only components cleanly.
- **Flavor detection:** `PsychoFrame.buildFlavor` must read `psychoframe_deps_is_gpl()` from the linked archive. Keep filesystem probes and flavor compiler flags out of `Package.swift`.
- **Modern FFmpeg C APIs Only:** Target FFmpeg 8/9 non-deprecated C APIs. Do not introduce deprecated codec, channel-layout, or side-data APIs.

## 5. Verification Commands and Safety Rules

- **Manifest integrity:** `swift package dump-package` (confirm clean parse and zero `Sparkle` or `ReelUI` dependency leakage).
- **Lint:** `swiftlint lint --strict` (repo enforces: no em/en dashes in code/comments/docs, no `try!` in `Sources/`, no `try?` in `ReelCore/*Store*.swift`, no network APIs in `Sources/`).
- **Build and test (isolated scratch path outside repo):**
  ```sh
  swift build --scratch-path "$TMPDIR/psycho-frame-<task>" --target <Target>
  SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8 REEL_NO_UPDATES=1 \
    swift test --scratch-path "$TMPDIR/psycho-frame-<task>" --filter <Suite>
  ```
- **Local Mac safety:** Never open GUI windows or steal focus, never emit audio (`REEL_ALLOW_AUDIO` stays unset), never read user personal folders (`~/Desktop`, `~/Documents` outside this repo, `~/Downloads`, `~/Movies`), and never run wildcard `rm -rf`.

## 6. Stop and Escalation Triggers

Stop immediately and report to the user if any of these occur:

- `Package.swift` fails `swift package dump-package` or leaks `Sparkle`/`ReelUI` into public products.
- `/.llm-work-log.md` is staged or tracked by Git (`git status --ignored` must always show it ignored and untracked).
- A task attempts to commit large binaries (`.a`, `.xcframework` binaries, tarballs, build outputs, media fixtures) into Git.
- An upstream seam cannot be exposed cleanly without invasive edits to `ReelCore` or `ReelEngine`.
- An FFmpeg header/ABI mismatch or GPL/LGPL build-flavor boundary breach is detected.

## 7. Local Work Log Schema (`/.llm-work-log.md`)

Create a clean local Git checkpoint commit at every milestone boundary. Batch opposite-provider audits after the core engine milestones, closer to project completion.

Maintain a local, untracked `/.llm-work-log.md` at the repo root (gitignored via `.gitignore`). Append one row per milestone or reviewable checkpoint using this exact Markdown table schema:

```markdown
| Date | Milestone | Provider | Tier | Files Changed | Verification Run | Audited By | Open Risks |
| --- | --- | --- | --- | --- | --- | --- | --- |
```
