# Harness file map

[Root index](../FILE-MAP.md)

## Harness package (Examples/PsychoFrameHarness/)
- `Package.swift`, `.swiftlint.yml` - Separate package (testing and inspection only), child lint config. The root manifest never references it

## Harness (Examples/PsychoFrameHarness/Sources/PsychoFrameHarness/)
- `Entry.swift` - `Entry.main` handles `--self-test`, `--smoke-test`, `--snapshot`, else the window
- `HarnessApp.swift` - `HarnessApp`, `HarnessDelegate` (Open With, About), `HarnessCommands` menus
- `Session.swift` - `Session`, `EngineOptions`, `InspectorTab`, DVD title and BDMV playlist, angle and export
- `Workspace.swift`, `TopBar.swift`, `TransportBar.swift` - Stage (double-click full screen, drag pan), `Guides`, `HarnessGlass`, `TopBar`, `TransportBar`, leaf `ClockReadout` and `Playhead`
- `HoverHelp.swift`, `PillPicker.swift`, `HelpCatalog.swift` - `hoverHelp(_:)`, `hoverHelpRegion(_:)`, `HoverTipLayout` (no-cover placement), `PillPicker` and `PillStyle` states, every `HoverTip`
- `Inspector.swift` - Picture (HDR, geometry, color), Tracks, Disc (DVD and BDMV browsers) and Telemetry panes
- `Workbench.swift` - HDR metadata provenance, universal chapters, packet strip, frame and SMPTE navigation
- `Comparison.swift` - Silent follower, synchronization, wipe, side-by-side and difference views, alignment and ROI metrics
- `ScopePanel.swift` - Live scope selection, stage pixel probe, density plots and false-color legend
- `ToolPanel.swift` - Cancellable off-clock audio QC, integrity, difference, contact sheet and still image jobs
- `Shortcuts.swift`, `SidecarSubtitle.swift` - `PlayerShortcut`, focus-safe `KeyRouter`, sidecar to ASS conversion
- `Verification.swift`, `Snapshots.swift`, `Fixtures.swift` - Headless checks, offscreen snapshots, synthetic media
