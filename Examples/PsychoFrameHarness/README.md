# PsychoFrameHarness

**Testing & Inspection Harness Only.** It exercises the PsychoFrame library and is not a
general-purpose media player. Build from the repository root on Apple Silicon with macOS 27+,
Swift 6.4 and the local PsychoFrameDeps XCFramework. The root package never references it.

## App bundle

~~~sh
scripts/package-harness-app.sh            # release build into build/PsychoFrameHarness.app
scripts/package-harness-app.sh --debug    # faster local build, same bundle path
~~~

The script writes `Contents/Info.plist` (macOS 27.0 minimum, Retina, Dark Mode, Open With for
`.mkv`, `.mp4`, `.mov`, `.ts`, `.m2ts`, `.vob`, `.iso`, `.ass`, `.srt`, `.vtt` and folders at
Alternate rank), an `AppIcon.icns` made from `assets/icon-dark-512.png`, and an ad-hoc signature.
It registers nothing with LaunchServices. Finder "Open With", Dock drops and media paths on the
command line all open in the running window.

## Headless modes

~~~sh
harness=build/PsychoFrameHarness.app/Contents/MacOS/PsychoFrameHarness
"$harness" --self-test --json /tmp/psychoframe-checks.json
"$harness" --smoke-test "$MEDIA" --json /tmp/psychoframe-media.json
"$harness" --snapshot /tmp/psychoframe-snapshots
~~~

`swift build --package-path Examples/PsychoFrameHarness` builds the same executable without the
bundle. The self-test needs Metal, the GPL build, and ffmpeg with libx264 and mkvpropedit on PATH;
it generates its media in temporary storage and shares the synthetic DVD generator through a
relative source symlink. The smoke test takes a local video, DVD directory or decrypted Blu-ray folder. Both stop on the first
failure, return nonzero, write optional JSON and always disable audio output. Snapshots render each
inspector tab offscreen in dark mode with synthetic artwork and flat stand-ins for Liquid Glass.

## Window

Launch without arguments. The chromeless viewport fills the stage; the glass transport floats at
the bottom and fades while playing once the pointer rests. Drop video files, a `VIDEO_TS` folder, a
UDF `.iso`, paired `.IFO`/`.BUP`/`.VOB` files, or a decrypted Blu-ray disc folder, `BDMV` folder or
`.mpls` playlist on the stage. Drop `.ass`, `.ssa`, `.srt` or `.vtt` on a loaded video to replace the
active live ASS slot without unloading it.

Double-click the picture to enter or leave full screen, the same as Control-Command-F. A single
click on the picture ends text editing so single-key shortcuts work again, and dragging the picture
pans it above 100% zoom. Pinch the trackpad over the picture to zoom in or out smoothly between 100%
and 400%. Zooming out keeps the picture against the stage edges and recenters it at 100%. Clicks on
the top bar, transport, inspector and empty-stage buttons keep their own behavior.

The inspector (Command-I) has four tabs. Picture: decoder, deinterlace (off under raw software
decode), HDR on or off (native EDR output or tone-mapped SDR for HDR10 and HLG; SDR video is
unaffected), crop, aspect, scaling, zoom 100% to 400% with pan, and color override. Tracks: audio and
embedded subtitle tracks, visibility, the A/B live ASS editor, custom fonts, waveform and overlays.
Disc: DVD titles or Blu-ray playlists, angles, chapters and lossless MKV export. Telemetry:
pipeline, colorimetry, field order, repeat pict, picture type, drops, GOP ring buffer, A-B range,
off-clock capture and the self-test. Safe areas show 93% action and 90% title bounds; overlapping subtitle boxes turn red.
Audio stays silent unless the host enables `REEL_ALLOW_AUDIO`.

## Keyboard shortcuts

Single-key shortcuts never fire while a text field or the ASS editor has focus.

| Keys | Action |
| --- | --- |
| Command-O / Shift-Command-O | Open media / Open DVD folder or ISO |
| Command-W / Command-Q | Close window / Quit |
| Control-Command-F or double-click the picture | Toggle full screen |
| Command-I | Show or hide the inspector |
| Space | Play or pause |
| , / . | Step back / forward 1 frame |
| Left / Right Arrow | Seek back / forward 5 seconds |
| Shift-Left / Shift-Right | Seek back / forward 1 second |
| Option-Left / Option-Right | Previous / next keyframe |
| Up / Down Arrow | Volume up / down 5% |
| M | Mute |
| S | Show or hide subtitles |
| [ / ] / \ | Slower / faster / normal speed (0.25x to 2x) |
| Command-+ / Command-- / Command-0 | Zoom in / out / reset to 100% |
| Trackpad pinch on the picture | Zoom in or out smoothly (100% to 400%) |
| C | Cycle crop mode (container crop, raw coded) |
| D | Toggle deinterlace |
| G | Safe area and subtitle bounds overlay |
