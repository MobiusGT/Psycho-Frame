# DVD and Blu-ray

Catalog, play, inspect, extract bitmap subtitles from, and losslessly export `VIDEO_TS` titles and decrypted Blu-ray playlists.

## Overview

Psycho Frame reads DVD-Video through `libdvdread` and `libdvdnav` in the GPL build, and decrypted
Blu-ray `BDMV` folders through a Swift parser over FFmpeg's `mpegts` demuxer in both builds. Check
``PsychoFrame/PsychoFrame/buildFlavor`` before offering DVD features.

| Feature | Capability | Build flavor |
| --- | --- | --- |
| DVD titles | ``PsychoFrameCapability/videoTSCatalog`` | GPL only |
| Blu-ray playlists | ``PsychoFrameCapability/bdmvCatalog`` | GPL and LGPL |

### Resolve a drop or Open panel selection

Pass every selected URL to ``DVDFolderResolver/resolve(_:dvdCSSLibraryPath:)``. It accepts media files,
a `VIDEO_TS` folder, a disc root, a UDF `.iso` image, paired `.IFO`, `.BUP`, and `.VOB` files, a `BDMV`
folder, or one `.mpls` playlist, and picks the main title or playlist:

```swift
let selection = try await DVDFolderResolver.resolve(urls)
try await controller.load(selection)
try await controller.load(selection.selectingTitle(3))          // another DVD title
```

For Blu-ray, ``ResolvedMediaSelection/selectingPlaylist(_:angle:)`` switches playlist and angle.
Pass the whole selection to the controller so temporary staging for a partial DVD selection lives
until the last player closes.

### DVD titles

``PsychoFrameTools/catalogDVD(at:dvdCSSLibraryPath:)`` lists titles with chapters, angles, and tracks
in a ``DVDCatalog``. Encrypted discs need a user-installed `libdvdcss`; pass its location through
``PsychoFrameConfiguration/dvdCSSLibraryPath`` or the tool's parameter, and check it with
``PsychoFrameTools/probeDVDCSSLibrary(at:)``. Psycho Frame never bundles or downloads it.

```swift
let disc = try await PsychoFrameTools.catalogDVD(at: folder)
if let title = disc.mainTitle {
    try await controller.load(.dvdTitle(folderURL: disc.rootURL, titleIndex: title.titleIndex), dvdCatalog: disc)
}
```

### Blu-ray playlists

Only decrypted folders play; a scrambled clip throws ``PsychoFrameError/encryptedBDMV(_:)``.
``PsychoFrameTools/catalogBDMV(at:)`` returns a ``BDMVCatalog`` without stub, duplicate, or incomplete
playlists. A playlist plays as one timeline from zero: each PlayItem is trimmed to its in and out times,
and seeks, steps, and the packet index cross PlayItem boundaries.

```swift
try await controller.openBDMVPlaylist(discRoot, playlistID: 800, angle: 1)
```

### Pre-flight remux planning and lossless export

Exports copy streams into Matroska without re-encoding and report progress from 0 to 1. Cancel the
owning task to stop an export and remove any staged temporary output.

```swift
let plan = try await PsychoFrameTools.inspectBDMVPlaylistRemux(
    from: discRoot, playlistID: 800, angle: 1, chapterRange: 2...4)
let report = try await PsychoFrameTools.exportBDMVPlaylistLosslessWithReport(
    from: discRoot, playlistID: 800, angle: 1, chapterRange: 2...4, to: output) { fraction in
    print(fraction)
}
```

``PsychoFrameTools/inspectBDMVPlaylistRemux(from:playlistID:angle:chapterRange:)`` returns a
``BDMVRemuxPlan`` with exact retained stream lists, omitted stream reasons (``BDMVOmittedStream``),
shared-PID audio and Dolby Vision enhancement-layer notes, and repacked payload estimates without
creating output files. Because pre-flight inspection demuxes and reads the selected packet range across
the playlist's `.m2ts` clips, running it on large playlists mounted over SMB or other network shares
incurs the same sequential read I/O cost as reading that range. Run inspection inside a cancellable
task so cancellation immediately aborts blocking reads.

``PsychoFrameTools/exportBDMVPlaylistLosslessWithReport(from:playlistID:angle:chapterRange:to:progress:)``
writes the staged Matroska file and returns a ``BDMVRemuxReport`` detailing per-stream packet counts,
timestamp corrections (``BDMVTimestampCorrections``), and actual output bytes.
``PsychoFrameTools/exportBDMVPlaylistLossless(from:playlistID:angle:chapterRange:to:progress:)``
provides the `Void`-returning entry point for hosts that do not need the report.

Blu-ray exports keep the main video, every audio stream, and PGS subtitles with playlist chapters and
STN languages, and rewrap LPCM as standard big-endian PCM.
``PsychoFrameTools/exportDVDTitleLossless(from:titleIndex:angle:chapterRange:to:dvdCSSLibraryPath:progress:)``
exports single DVD titles, and ``PsychoFrameTools/exportLosslessClip(from:range:to:progress:)`` copies
a ``PlaybackRange`` of any regular file.

### Bitmap subtitle extraction (PGS and DVD SPU)

``PsychoFrameTools/extractBitmapSubtitles(_:)`` streams ``BitmapSubtitleCue`` values (and
``PsychoFrameTools/extractAllBitmapSubtitles(_:)`` collects bounded results into
``BitmapSubtitleExtractionResult``) from Matroska, MPEG-TS, Blu-ray playlists, DVD titles, and
standalone `.sup` PGS streams. Each cue reports forced-object flags, canvas dimensions, premultiplied
RGBA8 ``BitmapSubtitleObject`` bitmaps, and ``DVDCLUTProvenance`` for DVD palettes.
