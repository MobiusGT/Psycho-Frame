# DVD and Blu-ray

Catalog, play and losslessly export `VIDEO_TS` titles and decrypted Blu-ray playlists.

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
a `VIDEO_TS` folder, a disc root, a UDF `.iso` image, paired `.IFO`, `.BUP` and `.VOB` files, a `BDMV`
folder or one `.mpls` playlist, and picks the main title or playlist:

```swift
let selection = try await DVDFolderResolver.resolve(urls)
try await controller.load(selection)
try await controller.load(selection.selectingTitle(3))          // another DVD title
```

For Blu-ray, ``ResolvedMediaSelection/selectingPlaylist(_:angle:)`` switches playlist and angle.
Pass the whole selection to the controller, so temporary staging for a partial DVD selection lives
until the last player closes.

### DVD titles

``PsychoFrameTools/catalogDVD(at:dvdCSSLibraryPath:)`` lists titles with chapters, angles and tracks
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
``PsychoFrameTools/catalogBDMV(at:)`` returns a ``BDMVCatalog`` without stub, duplicate or incomplete
playlists. A playlist plays as one timeline from zero: each PlayItem is trimmed to its in and out times,
and seeks, steps and the packet index cross PlayItem boundaries.

```swift
try await controller.openBDMVPlaylist(discRoot, playlistID: 800, angle: 1)
```

### Lossless export

Exports copy streams into Matroska without re-encoding and report progress from 0 to 1. Cancel the
owning task to stop an export.

```swift
try await PsychoFrameTools.exportDVDTitleLossless(
    from: folder, titleIndex: 1, chapterRange: 2...4, to: output)
try await PsychoFrameTools.exportBDMVPlaylistLossless(
    from: discRoot, playlistID: 800, angle: 1, chapterRange: nil, to: output) { fraction in
    print(fraction)
}
```

Blu-ray exports keep the main video, every audio stream and PGS subtitles with playlist chapters and
STN languages, and rewrap LPCM as standard PCM. ``PsychoFrameTools/exportLosslessClip(from:range:to:progress:)``
copies a ``PlaybackRange`` of any regular file.
