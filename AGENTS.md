<!-- PROJECT_ID: psycho-frame | REPO: Psycho-Frame -->
Guardrail (Coding Prompts Only): Every coding or implementation prompt (any prompt that edits files, writes code, or runs builds/tests) must begin with a matching `PROJECT_ID: psycho-frame` on Line 1. If a coding prompt is missing `PROJECT_ID` or it does not match `psycho-frame`, STOP IMMEDIATELY without reading files, editing code, or running commands, and reply ONLY with: `WRONG PROJECT: Prompt targets <X>, but this workspace is psycho-frame.` (Do NOT trigger this guardrail on pure planning, brainstorming, or Q&A prompts.)

# AGENTS.md (Psycho Frame Execution Contract)

This file is the repo-level execution contract for agents working in `MobiusGT/Psycho-Frame`.
Current library version is `PsychoFrame.version` = `0.3.0-dev` (v0.3.0 cycle).

- Read [`docs/FILE-MAP.md`](docs/FILE-MAP.md) first when locating unfamiliar files, symbols, or boundaries. Skip this step only when the task already gives the exact target file path or a stack trace.
- Prefer `swift-lsp` for symbol search, go-to-definition, references, hover types and diagnostics. Limit text searches to non-Swift files or a cold index.
- Update the relevant map whenever files are created, moved, renamed, deleted, or change primary responsibility. If a map exceeds 100 lines, split out a per-subsystem `FILE-MAP.md` and link it from the root index. Keep every path and entry intact.

## 1. Platform and Build Floor

- **OS and Architecture:** macOS 27+ (`platforms: [.macOS(.v27)]`), Apple Silicon (`arm64`) only.
- **Language Mode:** Swift 6.4+ with strict concurrency (`swiftLanguageModes: [.v6]`) with zero compiler warnings on Psycho Frame targets.
- The root manifest must have zero external SwiftPM dependencies and zero `unsafeFlags`.
- **Distribution Model:** Ad-hoc unsigned FOSS, **library-only Swift Package** (`PsychoFrame` product, plus optional `ReelCore`/`ReelEngine` libraries). Keep only a minimal local headless verification harness (`reelctl` executable target and Swift Testing suites). Do not ship or pull in `Sparkle`, `ReelUI`, or the standalone `Reel` macOS `.app` target.
- **Versioned Binary Distribution:** Downstream apps consume versioned SwiftPM tags whose `Package.swift` pins a `.binaryTarget` release URL and SwiftPM checksum (`PsychoFrameDeps-<flavor>.xcframework.zip` + `.sha256`) published via manual `workflow_dispatch` (`.github/workflows/build-deps-xcframework.yml`) onto a dedicated dependency release tag. Local development keeps `release = nil` (local `vendor/PsychoFrameDeps.xcframework`).
- **Embedded System-Media Isolation (Default Off):** `PsychoFrameConfiguration` defaults `integratesWithSystemMediaControls = false`, `allowsPictureInPicture = false`, and `deinterlaceMode = .off`. Embedded instances never register `MPNowPlayingInfoCenter` metadata, hijack `MPRemoteCommandCenter` media keys, enable Picture-in-Picture, or hold display sleep assertions unless explicitly opted in.
- **Concurrency Hygiene:** Prefer actors, `Sendable` value types, and structured concurrency (`withTaskGroup`). Avoid `@unchecked Sendable` except for tightly documented C/CoreMedia/Dispatch interop boxes (such as `CMReadySampleBuffer`, `CVReadOnlyPixelBuffer`, or lock-guarded memory-pressure wrappers).

## 2. Strict Additive Boundary (Upstream Maintainability)

Psycho Frame is a detached fork of `sdusteric/reel` maintained via Path-Filtered AI Triage Sync (see `docs/UPSTREAM_SYNC.md`).

- **Keep upstream edits minimal and surgical:** Only touch files in `Sources/ReelCore/`, `Sources/ReelEngine/`, or `Sources/CReelDeps/` to add small visibility adjustments or clean hook seams.
- **Isolate all Psycho Frame code:** Place new public types, controllers, utilities, and views in `Sources/PsychoFrame/`, or in separate additive extension files (for example `PlaybackEngine+<Feature>.swift` or `VideoOutput+<Feature>.swift`).
- **Preserve upstream history:** Do not refactor or reformat unrelated upstream code, and do not run raw `git merge upstream/main`.

## 3. Opt-In Modularity (Zero-Cost When Disabled)

Every bespoke Psycho Frame capability MUST be gated through `PsychoFrameConfiguration` and default to disabled with **zero runtime cost** when off (no background tasks, timers, memory-pressure sources, buffer retention, extra decode passes, or pixel conversions):

1. Demux-only video packet and keyframe index (`.packetIndex`, O(log n) frame/keyframe lookup, CFR/VFR detection)
2. Memory-capped GOP ring buffer (`.gopRingBuffer`, `<5 ms` stepping, neighborhood filmstrip access, Pause-to-Play and memory-pressure eviction)
3. Zero-copy YCbCr `CVPixelBuffer` frame tap with lazy `makeBGRA()` / `makeCGImage()` (`.zeroCopyYCbCrFrameTap` / `.frameTap`)
4. Raw interlaced software decode (`.rawInterlacedSoftwareDecode`, default-off `deinterlaceMode`)
5. Pipeline telemetry and live `PlaybackDiagnostics` (`.pipelineTelemetry`) + per-frame metadata (`.frameTelemetry`)
6. Headless luma frame checksum (`.headlessLumaFrameChecksum`)
7. Timeline and audio tooling (M3B: bounded A-B range/pre-roll, pitch-preserved rate + 60 ms step bursts, external audio sync `.externalAudioSync`, live A/B source swap and clock sync, off-clock `captureFrame(atMs:includeSubtitles:)`, active-track exact-PTS audio peaks `.exactPTSAudioPeaks`, background keyframe thumbnail strip `.backgroundKeyframeThumbnailStrip`, lossless clip export)
8. In-memory dual-track `libass` hot-reload, custom fonts, rendered bounding rects, and HDR reference white (M4: `.inMemoryLibassHotReload`)
9. `VIDEO_TS` catalog and lossless single-title `VIDEO_TS` export (M5: `.videoTSCatalog`, GPL build flavor)

Runtime session policies (`ViewportDisplayPolicy`, `ViewportTransform` + `PlayRes` mapping, per-session `ColorOverride`, `DeinterlaceMode`) apply cleanly without breaking hardware VideoToolbox decoding.

## 4. Dependency and Licensing Contract

- **Static Vendor Packaging:** Static `arm64` vendor dependencies live in `PsychoFrameDeps.xcframework` (no local `vendor/prefix` paths or `.unsafeFlags` in `Package.swift`).
- **Never import Homebrew FFmpeg headers:** Swift's Clang importer must only see the repo's vendored headers. Homebrew FFmpeg headers have a different struct layout and cause runtime `SIGBUS`.
- **Native baseline for the 0.3.0 cycle:** `deps-0.3.0` adds static libzimg 3.0.6, the FFmpeg 9.1 libavfilter allowlist and standalone `sup` demuxing in both flavors. Keep `pullup` GPL-only. For 10-bit IVTC, split before converting the analysis branch to 8-bit and pass the clean branch to `fieldmatch=ppsrc=1`.
- **GPL/LGPL Build-Flavor Seam:** v1 builds GPL-3.0 FFmpeg (`--enable-gpl --enable-version3` with `libdvdread` and `libdvdnav` for `VIDEO_TS`) behind an explicit build-flavor seam (`gpl` vs. `lgpl`) so a future dual LGPL/GPL (`Option C`) release can omit GPL-only components cleanly.
- **Flavor detection:** `PsychoFrame.buildFlavor` must read `psychoframe_deps_is_gpl()` from the linked archive. Keep filesystem probes and flavor compiler flags out of `Package.swift`.
- **Modern FFmpeg C APIs Only:** Target FFmpeg 8/9 non-deprecated C APIs. Do not introduce deprecated codec, channel-layout, or side-data APIs.
- **License Allowlist:** Psycho Frame and its C bridge are MIT. Static vendor code may only be FFmpeg (GPL-3.0-or-later `gpl` flavor or LGPL-2.1-or-later `lgpl` flavor), dav1d (BSD-2-Clause), libass (ISC), FreeType (FTL option), FriBidi (LGPL-2.1-or-later), HarfBuzz (Old MIT), zimg (WTFPL), and, in the `gpl` flavor only, libdvdread and libdvdnav (GPL-2.0-or-later). Never bundle or download `libdvdcss` (runtime user install only), never `--enable-nonfree`, and update `THIRD_PARTY_LICENSES.md` in the same change as any dependency edit.

- **M10A-2 opt-in exception:** Only `PsychoFramePlacebo` may use the separate arm64 `PsychoFramePlaceboDeps.xcframework`. Allow libplacebo (LGPL-2.1-or-later), xxHash (BSD-2-Clause), Mesa/KosmicKrisp (MIT), Vulkan-Loader, shaderc and SPIRV-Tools (Apache-2.0), Vulkan-Headers and SPIRV-Headers (Apache-2.0/MIT and permissive Khronos notices), glslang (BSD-2-Clause, BSD-3-Clause, MIT, Apache-2.0). Run `scripts/placebo-deps.sh` to package the static libraries with the prebuilt SDK loader and ICD. Keep these dependencies out of all playback products. Use `--placebo-spike` headlessly with no Vulkan environment overrides.

## 5. Verification Commands and Safety Rules

- **Manifest integrity:** `swift package dump-package` (confirm clean parse and zero `Sparkle` or `ReelUI` dependency leakage).
- **Lint:** `swiftlint lint --strict` (repo enforces: no em/en dashes in code/comments/docs, no `try!` in `Sources/`, no `try?` in `ReelCore/*Store*.swift`, no network APIs in `Sources/`).
- **Build and test (isolated scratch path outside repo):**
  ```sh
  swift build --scratch-path "$TMPDIR/psycho-frame-<task>" --target <Target>
  SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8 REEL_NO_UPDATES=1 \
    swift test --scratch-path "$TMPDIR/psycho-frame-<task>" --filter <Suite>
  ```
- **Harness (testing and inspection only, never a general-purpose player):** a separate package that the root manifest never references.
  ```sh
  swift build --package-path Examples/PsychoFrameHarness --scratch-path "$TMPDIR/psycho-frame-<task>-harness"
  swiftlint lint --strict --config Examples/PsychoFrameHarness/.swiftlint.yml   # root plus harness (the root config skips Examples/)
  scripts/package-harness-app.sh [--debug] [--scratch-path <dir>]   # build/PsychoFrameHarness.app (gitignored)
  REEL_HOME="$(mktemp -d)" REEL_NO_UPDATES=1 build/PsychoFrameHarness.app/Contents/MacOS/PsychoFrameHarness --self-test
  ```
  `--self-test` and `--smoke-test <media>` must stay headless, silent and exit `0`. `--snapshot <dir>` renders offscreen dark-mode PNGs for UI review (Liquid Glass is flattened there by design).
- **Upstream cadence:** run the monthly `sdusteric/reel` checklist in `docs/UPSTREAM_SYNC.md` (`scripts/upstream-triage.sh`).
- **CI:** `.github/workflows/*.yml` stay `workflow_dispatch` only and pin Node 24 action majors (`actions/checkout@v6`, `actions/upload-artifact@v7`, `actions/download-artifact@v8`).
- **Local Mac safety:** Use headless modes and `--snapshot` for UI review. Never open windows, steal focus, emit audio, read personal folders outside the repo or run wildcard `rm -rf`. Leave `REEL_ALLOW_AUDIO` unset.

## 6. Stop and Escalation Triggers

Stop immediately and report to the user if any of these occur:

- `Package.swift` fails `swift package dump-package` or leaks `Sparkle`/`ReelUI` into public products.
- `/.llm-work-log.md` is staged or tracked by Git (`git status --ignored` must always show it ignored and untracked).
- A task attempts to commit large binaries (`.a`, `.xcframework` binaries, tarballs, build outputs, media fixtures) into Git.
- An upstream seam cannot be exposed cleanly without invasive edits to `ReelCore` or `ReelEngine`.
- An FFmpeg header/ABI mismatch or GPL/LGPL build-flavor boundary breach is detected.
- The root `Package.swift` gains `unsafeFlags`, a harness reference, or an executable product.
- A coding or implementation prompt lacks a matching `PROJECT_ID: psycho-frame` on Line 1. Follow the guardrail above and reply only with its specified message.

## 7. Local Work Log Schema (`/.llm-work-log.md`)

Create a clean local Git checkpoint commit at every milestone boundary. Batch opposite-provider audits after the core engine milestones, closer to project completion.

Maintain a local, untracked `/.llm-work-log.md` at the repo root (gitignored via `.gitignore`). Append one row per milestone or reviewable checkpoint using this exact Markdown table schema:

```markdown
| Date | Milestone | Provider | Tier | Files Changed | Verification Run | Audited By | Open Risks |
| --- | --- | --- | --- | --- | --- | --- | --- |
```
