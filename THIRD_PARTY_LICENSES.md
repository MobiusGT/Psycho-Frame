# PsychoFrameDeps third-party licenses

[scripts/deps.sh](https://github.com/MobiusGT/Psycho-Frame/blob/main/scripts/deps.sh)
pins the source archives below. The effective license of the default **gpl**
bundle is **GPL-3.0-or-later**. FFmpeg enables `--enable-gpl --enable-version3`,
links libdvdread and libdvdnav, and includes the DVD-Video demuxer and pullup filter. The optional
**lgpl** bundle is **LGPL-2.1-or-later** and omits those libraries, the
demuxer and pullup. Both builds include zscale, MPEG-2 video, DVD and PGS
subtitle decoding, and standalone SUP demuxing.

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

## Optional PsychoFramePlaceboDeps spike

Only the opt-in product and inspection harness use this separate artifact.
[scripts/placebo-deps.sh](scripts/placebo-deps.sh) verifies the archive digests
and downloads the notices into the framework's `Resources/Licenses`.
The core FFmpeg flavor and its license inventory do not change.

| Component | Pinned source | License |
| --- | --- | --- |
| [libplacebo](https://github.com/haasn/libplacebo/tree/v7.387.0) | v7.387.0, static, internal DoVi, no libdovi | LGPL-2.1-or-later |
| [xxHash](https://github.com/Cyan4973/xxHash/tree/v0.8.3) | v0.8.3, inline | BSD-2-Clause |
| [KosmicKrisp / Mesa](https://github.com/LunarG/KosmicKrisp/tree/vulkan-sdk-1.4.370.0) | LunarG macOS SDK 1.4.370.0, arm64 ICD | MIT, see Mesa notices |
| [Vulkan-Loader](https://github.com/KhronosGroup/Vulkan-Loader/tree/vulkan-sdk-1.4.370.0) and Vulkan-Headers | Same SDK, arm64 loader | Apache-2.0, MIT (headers), permissive notices |
| [shaderc](https://github.com/google/shaderc/tree/a990be083b48bd2357fe0c2db553ca92ac125494) | Same SDK, static combined archive, [SDK revision list](https://github.com/google/shaderc/blob/c4c0e3283f08a6b5706c8dc4372fbab2c20092eb/known_good.json) | Apache-2.0 |
| glslang, SPIRV-Tools and SPIRV-Headers | Included via shaderc, same SDK | glslang BSD-2-Clause, BSD-3-Clause, MIT and Apache-2.0, SPIRV-Tools Apache-2.0, SPIRV-Headers Khronos permissive notices |

For redistribution retain the notices, provide the corresponding libplacebo source
and build instructions and preserve the ability to replace the dynamic framework.
The local spike has no published binary release.
