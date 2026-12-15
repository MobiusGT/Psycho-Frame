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

## Monthly Cadence

Run one sync in the first week of every month, even when upstream looks quiet:

1. `git fetch upstream`, then `git switch -c sync/upstream-YYYY-MM-DD main`.
2. Run `scripts/upstream-triage.sh` (`--no-fetch` offline). It stops if the last Sync Log SHA
   is no longer an ancestor of `upstream/main`; resolve that before anything else.
3. Triage each printed commit as Adopt, Adapt or Skip (workflow step 3), seam overlaps first.
4. Apply path-scoped changes only (workflow step 4) and run the printed merge gate until it passes. Lint the
   harness with `swiftlint lint --strict --config Examples/PsychoFrameHarness/.swiftlint.yml`, because the
   root config (and the printed harness lint line) skips `Examples/`.
5. Append a Sync Log row with the full upstream tip SHA, even when every commit was skipped, so the
   next month starts from the new high-water mark. Add a work-log row and merge locally; push only when asked.

## Path-Filtered AI Triage Sync Workflow

Do **not** run a raw `git merge upstream/main`: upstream commits frequently touch `ReelUI`, the `Reel` app target, `Package.swift` (Sparkle), and release scripts that Psycho Frame intentionally excludes.

Instead, run this workflow whenever syncing upstream fixes:

1. Create a `sync/upstream-YYYY-MM-DD` branch and run `scripts/upstream-triage.sh`.
   Use `--no-fetch` offline or `--upstream-ref <ref>` to inspect another tip.
   The final Sync Log row supplies the last reviewed SHA. Candidates are limited
   to ReelCore, ReelEngine, CReelDeps and scripts/deps.sh. **HIGH-RISK SEAM OVERLAP**
   means the commit touches a file changed locally since that SHA. Review
   **STANDARD** changes too, including any coupled support files.

2. **Inspect path-filtered diffs for each candidate commit:**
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

3. **Triage each commit into one of three dispositions:**
   - **Adopt:** Bug fixes, correctness/crash fixes, HDR/color/subtitle fixes, performance wins, or FFmpeg patch updates confined to tracked paths. Apply directly (with matching core/engine unit tests where applicable).
   - **Adapt:** Useful engine or dependency changes that intersect Psycho Frame's seams (for example `scripts/deps.sh` version bumps that must be reconciled with `PsychoFrameDeps.xcframework` and the GPL-3.0 / LGPL build-flavor seam, or `PlaybackEngine` hook points used by `Sources/PsychoFrame/`). Port surgically while keeping edits to upstream files minimal.
   - **Skip:** Standalone app UI, Reel-specific user preferences, IINA migration helpers, Sparkle auto-update wiring, or changes superseded by Psycho Frame's architecture.

4. **Apply changes safely:**
   - Prefer `git cherry-pick --no-commit <COMMIT_SHA>` followed by resetting/discarding any changes outside tracked paths, or apply a path-scoped patch (`git diff <COMMIT_SHA>^ <COMMIT_SHA> -- <tracked-paths> | git apply --3way`).
   - Respect the **Strict Additive Boundary** in `AGENTS.md`: never move Psycho Frame bespoke logic into upstream files during conflict resolution.
   - Never pull Homebrew header search paths or deprecated FFmpeg C APIs into `CReelDeps` or `ReelEngine`.

5. **Mandatory merge gate** on the sync branch
   - Run the exact commands printed by the script for manifest integrity, strict lint,
     the PsychoFrame build, PsychoFrameTests, ReelCoreTests and the standalone
     PsychoFrameHarness `--self-test`. Require all checks to pass before merging.
   - For engine changes also run ReelEngineTests. For dependency or bridge changes,
     rebuild the XCFramework first and recheck headless reelctl.

6. **Record the sync** in the local work log and append the reviewed upstream tip
   and dispositions below. Keep the full 40-character SHA in the second column.

## Sync Log

| Date | Synced Upstream SHA | Upstream Tag | Adopted / Adapted / Skipped Summary |
| --- | --- | --- | --- |
| 2026-12-12 | `c08012951ce8ac8bfbf94705661c25495a49f108` | `v0.1.5` | M0 initial fork baseline established; `upstream` remote added and ancestry verified. |
