# PsychoFrameDeps third-party licenses

The default `gpl` static bundle is GPL-3.0-or-later. FFmpeg enables GPL and
version 3 code and links both VideoLAN DVD libraries. The `lgpl` build uses
LGPL-2.1-or-later FFmpeg and omits the DVD libraries and DVD-Video demuxer.
The MPEG-2 and DVD subtitle decoders remain available in both builds.

| Static library | Pinned version | License | Flavors |
| --- | --- | --- | --- |
| [FFmpeg](https://ffmpeg.org/legal.html) libavcodec, libavformat, libavutil, libswresample, libswscale | 9.1 | GPL-3.0-or-later or LGPL-2.1-or-later as configured above | Both |
| [dav1d](https://code.videolan.org/videolan/dav1d) | 1.5.4 | BSD-2-Clause | Both |
| [libass](https://github.com/libass/libass) | 0.17.5 | ISC | Both |
| [HarfBuzz](https://github.com/harfbuzz/harfbuzz) | 15.0.0 | Old MIT (MIT-style) | Both |
| [FreeType](https://freetype.org/license.html) | 2.15.0 | FreeType Project License (FTL) selected from FTL or GPL-2.0-or-later | Both |
| [FriBidi](https://github.com/fribidi/fribidi) | 1.0.17 | LGPL-2.1-or-later | Both |
| [libdvdread](https://code.videolan.org/videolan/libdvdread) | 7.1.1 | GPL-2.0-or-later | GPL only |
| [libdvdnav](https://code.videolan.org/videolan/libdvdnav) | 7.0.0 | GPL-2.0-or-later | GPL only |

Portions of this software are copyright © 2026 The FreeType Project
(https://freetype.org). All rights reserved. This software is based in part
on the work of the Independent JPEG Group.

The archive also contains Reel's MIT-licensed C bridge from this checkout.
The XCFramework's `Licenses` directory includes the license texts and notices.
Apple frameworks, zlib, bzip2, iconv and libc++ are system dependencies.
libdvdread may load a user-installed libdvdcss at runtime. The bundle contains
no libdvdcss code or headers.

## Rebuilding and distributing

Use the release revision of `scripts/deps.sh` for the source URLs, SHA-256
pins and configure options, including `scripts/patches/ffmpeg-vp9-tile-check.patch`.
Run it and `scripts/package-xcframework.sh` with the same `PSYCHOFRAME_FLAVOR`.
Set both `FFMPEG_VERSION` and `FFMPEG_SHA` for an alternate pin and update
this inventory before distribution.

When distributing binaries, provide the corresponding source, patches,
build scripts and license notices for that build. For static LGPL distribution,
also provide a way to relink with modified libraries. See the
[FFmpeg licensing guidance](https://ffmpeg.org/legal.html),
[GPLv3](https://www.gnu.org/licenses/gpl-3.0.html) and
[LGPLv2.1](https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html).
