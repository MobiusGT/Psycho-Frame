# File Map

Keep new playback features in `Sources/PsychoFrame/`. Limit upstream changes in `ReelCore`, `ReelEngine` and `CReelDeps` to small hooks or visibility changes. Keep Placebo dependencies and the harness separate from playback products.
Skip `vendor/`, `build/` and `.build/`. Resolve filenames relative to each heading. For oversized files such as `PlaybackEngine.swift`, use `swift-lsp` to jump to definitions and references or inspect diagnostics.

## Subsystem maps

The linked maps list files relative to their directory headings.
Update the owning map when adding a file or changing its responsibility.

| Area | Map |
| --- | --- |
| Package, C bridge and ReelEngine | [Engine](file-maps/engine.md) |
| Public library and off-clock tools | [Library](file-maps/library.md) |
| Placebo spike and verification app | [Harness](file-maps/harness.md) |
| Native dependency packaging and workflows | [Release](file-maps/release.md) |
| Feature fixtures and test suites | [Tests](file-maps/tests.md) |

## Finding a feature

### Playback and display

- Start with the [library map](file-maps/library.md) for configuration and capabilities.
- Controller extensions own seeking, audio, subtitle and frame operations.
- Viewport policies and transforms live beside the viewport.
- For the synchronizer, demuxer and renderers see the [engine map](file-maps/engine.md).

### Audio analysis

- See the [library map](file-maps/library.md) for audio extraction and QC.
- Waveform peaks and PCM share the decoded sample clock.
- PCM requests select the track, range, layout, format and output rate.
- The audio probe is a bounded mono extraction.
- Loudness and channel statistics share a single streaming pass.
- Analytical references and PCM fixtures are in the [tests map](file-maps/tests.md).

### Video analysis

- Use the [library map](file-maps/library.md) for rational timing and packet indexes.
- Frame identity and provenance describe source fields and processing.
- Frame extraction, metrics and scanning work off the playback clock.
- The [harness map](file-maps/harness.md) includes the isolated Placebo spike.

### Disc sources

- The [library map](file-maps/library.md) covers catalog, selection and export.
- The [engine map](file-maps/engine.md) covers PlayItem splicing and seeking.

### Verification and distribution

- Locate fixtures and feature suites in the [tests map](file-maps/tests.md).
- Find headless harness entry points in the [harness map](file-maps/harness.md).
- See the [release map](file-maps/release.md) for packaging and CI.
- Consult [release notes](RELEASING.md) for binary target publication.
- See [upstream sync](UPSTREAM_SYNC.md) before incorporating Reel changes.
