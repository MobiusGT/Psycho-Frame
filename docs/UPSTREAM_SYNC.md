# Upstream Sync Policy (`sdusteric/reel`)

`MobiusGT/Psycho-Frame` is a detached fork of `sdusteric/reel` maintained as a library-only Swift Package (`PsychoFrame`). We track upstream engine improvements selectively using a **Path-Filtered AI Triage Sync** workflow rather than blanket merges from `upstream/main`.

## Remotes and Base Ancestry

| Field | Value |
| --- | --- |
| Origin Remote | `https://github.com/MobiusGT/Psycho-Frame.git` |
| Upstream Remote | `https://github.com/sdusteric/reel.git` |
| Base Upstream Commit SHA | `c08012951ce8ac8bfbf94705661c25495a49f108` (`c080129`) |
| Base Upstream Tag | `v0.1.5` |
| Base Commit Date | `2026-12-09 01:38:27 -0700` |
| Base Commit Subject | `Fix subtitle overlap with controller on open, next episode, and Mini Player transitions, and bump to 0.1.5` |
| Verified Ancestry (`git merge-base HEAD upstream/main`) | `c08012951ce8ac8bfbf94705661c25495a49f108` (verified 2026-12-12) |

## Tracked vs. Skipped Upstream Paths

### Tracked Paths (Evaluate on Every Sync)

- `Sources/ReelCore/` (core domain types, timing, track state, seek planning, dynamic range plans)
- `Sources/ReelEngine/` (FFmpeg demux/decode, VideoToolbox, AudioOutput, `libass` subtitle rendering, frame grabbing, thumbnails)
- `Sources/CReelDeps/` (C shim and public umbrella header `CReelDeps.h`)
- `scripts/deps.sh` (upstream dependency pins, configure flags, and build steps; adapted to preserve Psycho Frame's XCFramework and GPL/LGPL build-flavor seam)
- Coupled support paths when referenced by tracked commits: `scripts/patches/`, `Sources/ReelObjCSupport/`, `Tests/ReelCoreTests/`, `Tests/ReelEngineTests/`

### Skipped Paths (Never Pull into Psycho Frame)

- `Sources/ReelUI/` (standalone player SwiftUI/AppKit chrome)
- `Sources/Reel/` (standalone macOS `.app` executable target and Sparkle updater wiring)
- `Tests/ReelUITests/` and `Tests/ReelTests/`
- Sparkle dependencies in `Package.swift` / `Package.resolved`
- App packaging, signing, screenshot, and release automation (`scripts/bundle.sh`, `scripts/release.sh`, `scripts/shots.sh`, `scripts/check-signing.sh`, `resources/`)

## Path-Filtered AI Triage Sync Workflow

Do **not** run a raw `git merge upstream/main`: upstream commits frequently touch `ReelUI`, the `Reel` app target, `Package.swift` (Sparkle), and release scripts that Psycho Frame intentionally excludes.

Instead, run this workflow whenever syncing upstream fixes:

1. **Fetch upstream:**
   ```sh
   git fetch upstream
   ```

2. **List candidate commits touching tracked paths since the last synced SHA:**
   ```sh
   git log --reverse --oneline <LAST_SYNCED_SHA>..upstream/main -- \
     Sources/ReelCore \
     Sources/ReelEngine \
     Sources/CReelDeps \
     scripts/deps.sh \
     scripts/patches \
     Sources/ReelObjCSupport
   ```

3. **Inspect path-filtered diffs for each candidate commit:**
   ```sh
   git show --stat <COMMIT_SHA>
   git show <COMMIT_SHA> -- \
     Sources/ReelCore \
     Sources/ReelEngine \
     Sources/CReelDeps \
     scripts/deps.sh \
     scripts/patches \
     Sources/ReelObjCSupport
   ```

4. **Triage each commit into one of three dispositions:**
   - **Adopt:** Bug fixes, correctness/crash fixes, HDR/color/subtitle fixes, performance wins, or FFmpeg patch updates confined to tracked paths. Apply directly (with matching core/engine unit tests where applicable).
   - **Adapt:** Useful engine or dependency changes that intersect Psycho Frame's seams (for example `scripts/deps.sh` version bumps that must be reconciled with `PsychoFrameDeps.xcframework` and the GPL-3.0 / LGPL build-flavor seam, or `PlaybackEngine` hook points used by `Sources/PsychoFrame/`). Port surgically while keeping edits to upstream files minimal.
   - **Skip:** Standalone app UI, Reel-specific user preferences, IINA migration helpers, Sparkle auto-update wiring, or changes superseded by Psycho Frame's architecture.

5. **Apply changes safely:**
   - Prefer `git cherry-pick --no-commit <COMMIT_SHA>` followed by resetting/discarding any changes outside tracked paths, or apply a path-scoped patch (`git diff <COMMIT_SHA>^ <COMMIT_SHA> -- <tracked-paths> | git apply --3way`).
   - Respect the **Strict Additive Boundary** in `AGENTS.md`: never move Psycho Frame bespoke logic into upstream files during conflict resolution.
   - Never pull Homebrew header search paths or deprecated FFmpeg C APIs into `CReelDeps` or `ReelEngine`.

6. **Verify before committing:**
   - Run `swift package dump-package` (confirm zero Sparkle or `ReelUI` leakage).
   - Run `swiftlint lint --strict`.
   - Run Swift Testing suites (`ReelCoreTests`, `ReelEngineTests`, and `PsychoFrameTests`) with `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8` and `REEL_NO_UPDATES=1`.
   - If `scripts/deps.sh` or `CReelDeps` changed, rebuild the static vendor deps / `PsychoFrameDeps.xcframework` and re-verify headless `reelctl` checks.

7. **Record the sync:**
   - Append a row to the Sync Log below with the new high-water upstream SHA and triage summary.
   - Log the session in local untracked `/.llm-work-log.md`.

## Sync Log

| Date | Synced Upstream SHA | Upstream Tag | Adopted / Adapted / Skipped Summary |
| --- | --- | --- | --- |
| 2026-12-12 | `c08012951ce8ac8bfbf94705661c25495a49f108` | `v0.1.5` | M0 initial fork baseline established; `upstream` remote added and ancestry verified. |
