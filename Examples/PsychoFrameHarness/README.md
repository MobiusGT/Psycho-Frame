# PsychoFrameHarness

Build from the repository root on Apple Silicon with macOS 27+, Swift 6.4 and
the local PsychoFrameDeps XCFramework.

~~~sh
swift build --package-path Examples/PsychoFrameHarness
harness=Examples/PsychoFrameHarness/.build/debug/PsychoFrameHarness
"$harness" --self-test --json /tmp/psychoframe-checks.json
"$harness" --smoke-test "$MEDIA" --json /tmp/psychoframe-media.json
"$harness" --snapshot /tmp/psychoframe-snapshots
~~~

The self-test needs Metal, the GPL build, ffmpeg with libx264 and mkvpropedit on
PATH. It shares the synthetic DVD generator via a relative source symlink. It
runs in temporary storage and needs no media files. The smoke test accepts a
local video or DVD directory and selects the first non-stub title. The checks
stop on failure and return a nonzero status. JSON is optional. Native decoder
diagnostics go to stderr. Both tests always disable audio output. Snapshots use
synthetic artwork and the same window content rendered offscreen.

Launch without arguments for the interactive inspector. Drop a file or folder
on the viewport or use Command-O. Safe areas show 93% action and 90% title
bounds. Intersecting subtitle boxes turn red. In Tracks, edit and apply each
ASS slot once, then switch slots to compare without reparsing. Audio output
stays silent unless the host explicitly enables REEL_ALLOW_AUDIO. In silent
sessions the step-audio toggle reports the peak of each 60 ms burst. Tools
selects DVD titles and captures a frame without moving the playback clock.
