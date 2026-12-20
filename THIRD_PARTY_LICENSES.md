# PsychoFrameDeps third-party licenses

[scripts/deps.sh](https://github.com/MobiusGT/Psycho-Frame/blob/main/scripts/deps.sh)
pins the source archives below. The effective license of the default **gpl**
bundle is **GPL-3.0-or-later**. FFmpeg enables `--enable-gpl --enable-version3`,
links libdvdread and libdvdnav, and includes the DVD-Video demuxer and pullup filter. The optional
**lgpl** bundle is **LGPL-2.1-or-later** and omits those libraries, the
demuxer and `pullup`. Both builds include the audited LGPL `libavfilter` allowlist
(`zscale`, `bwdif`, `setpts`, `detelecine`, `fieldmatch`, `decimate`, `split`,
`fps`, `dejudder`, `format`, `scale`, `crop`, `aresample`), MPEG-2 video,
`pgssub` and `dvdsub` bitmap subtitle decoding, and standalone `sup` demuxing.

| Static dependency (source archive) | Pinned version | License | Bundled notice in `Licenses/` |
| --- | --- | --- | --- |
| [FFmpeg](https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz) (libavformat, libavcodec, libavfilter, libavutil, libswscale, libswresample) | 9.1 | GPL-3.0-or-later or LGPL-2.1-or-later by flavor | `COPYING.LGPLv2.1`, plus `COPYING.GPLv2` and `COPYING.GPLv3` for gpl |
| [zimg](https://github.com/sekrit-twc/zimg/archive/refs/tags/release-3.0.6.tar.gz) | v3.0.6 | WTFPL v2 | `zimg.txt` |
| [dav1d](https://code.videolan.org/videolan/dav1d/-/archive/1.5.4/dav1d-1.5.4.tar.bz2) | 1.5.4 | BSD-2-Clause | `dav1d.txt` |
| [libass](https://github.com/libass/libass/releases/download/0.17.5/libass-0.17.5.tar.xz) | 0.17.5 | ISC | `libass.txt` |
| [FreeType](https://github.com/freetype/freetype/archive/refs/tags/VER-2-15-0.tar.gz) | 2.15.0 | FreeType Project License (FTL option) | `FTL.TXT` |
| [FriBidi](https://github.com/fribidi/fribidi/releases/download/v1.0.17/fribidi-1.0.17.tar.xz) | 1.0.17 | LGPL-2.1-or-later | `fribidi.txt` |
| [HarfBuzz](https://github.com/harfbuzz/harfbuzz/releases/download/15.0.0/harfbuzz-15.0.0.tar.xz) | 15.0.0 | Old MIT | `harfbuzz.txt` |
| [libdvdread](https://download.videolan.org/pub/videolan/libdvdread/7.1.1/libdvdread-7.1.1.tar.xz) (gpl only) | 7.1.1 | GPL-2.0-or-later | `libdvdread.txt` |
| [libdvdnav](https://download.videolan.org/pub/videolan/libdvdnav/7.0.0/libdvdnav-7.0.0.tar.xz) (gpl only) | 7.0.0 | GPL-2.0-or-later | `libdvdnav.txt` |

Portions of this software are copyright © 2026 The FreeType Project
(https://freetype.org). All rights reserved. This software is based in part
on the work of the Independent JPEG Group.

The archive also contains Reel's MIT-licensed C bridge from this checkout.
The XCFramework's `Licenses` directory includes `LICENSE` for the bridge,
this inventory and the notices above. Each component's `.txt` file is a
copy of its upstream `COPYING` file.
Apple frameworks, zlib, bzip2, iconv and libc++ are system dependencies.
libdvdread may load a user-installed libdvdcss at runtime. The bundle contains
no libdvdcss code or headers.

## zimg license

[Upstream zimg](https://github.com/sekrit-twc/zimg) distributes v3.0.6 under the WTFPL.

~~~text
            DO WHAT THE FUCK YOU WANT TO PUBLIC LICENSE
                    Version 2, December 2004

 Copyright (C) 2004 Sam Hocevar <sam@hocevar.net>

 Everyone is permitted to copy and distribute verbatim or modified
 copies of this license document, and changing it is allowed as long
 as the name is changed.

            DO WHAT THE FUCK YOU WANT TO PUBLIC LICENSE
   TERMS AND CONDITIONS FOR COPYING, DISTRIBUTION AND MODIFICATION

  0. You just DO WHAT THE FUCK YOU WANT TO.
~~~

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
