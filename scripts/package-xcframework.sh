#!/usr/bin/env bash
# Package the completed prefix from deps.sh. No header or archive searches outside it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="$ROOT/vendor"
PREFIX="$VENDOR/prefix"
BUILD="$VENDOR/build"
BRIDGE="$ROOT/Sources/CReelDeps"
NAME=PsychoFrameDeps
fail() { echo "error: $*" >&2; exit 1; }

[ -f "$PREFIX/.flavor" ] || fail "Run scripts/deps.sh first"
flavor="$(cat "$PREFIX/.flavor")"
target="$(cat "$PREFIX/.deployment-target")"
[ "$flavor" = "${PSYCHOFRAME_FLAVOR:-$flavor}" ] || fail "Rebuild for the requested flavor"
[ "$target" = "${MACOSX_DEPLOYMENT_TARGET:-$target}" ] || fail "Rebuild for the requested deployment target"
libraries=(avfilter zimg avformat avcodec avutil swscale swresample dav1d ass freetype fribidi harfbuzz)
case "$flavor" in
  gpl) is_gpl=1; license="GPL version 3 or later"; libraries+=(dvdread dvdnav) ;;
  lgpl) is_gpl=0; license="LGPL version 2.1 or later" ;;
  *) fail "Unknown prefix flavor" ;;
esac
grep -Fxq "#define FFMPEG_LICENSE \"$license\"" "$BUILD/ffmpeg/config.h" || fail "FFmpeg license disagrees with prefix flavor"
archives=("$PREFIX"/lib/*.a)
[ "${#archives[@]}" = "${#libraries[@]}" ] || fail "Unexpected archive set in $PREFIX/lib"
for lib in "${libraries[@]}"; do
  [ -f "$PREFIX/lib/lib$lib.a" ] || fail "Missing lib$lib.a"
done
[ -f "$PREFIX/include/zimg.h" ] || fail "Missing zimg.h"
for dir in libavfilter libavformat libavcodec libavutil libswscale libswresample dav1d ass freetype2 fribidi harfbuzz; do
  [ -d "$PREFIX/include/$dir" ] || fail "Missing $dir headers"
done
for dir in dvdread dvdnav; do
  if [ "$is_gpl" = 1 ]; then
    [ -d "$PREFIX/include/$dir" ] || fail "Missing $dir headers"
  else
    [ ! -e "$PREFIX/include/$dir" ] || fail "Unexpected $dir headers"
  fi
done

stage="$(mktemp -d "$BUILD/package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
headers="$stage/Headers"
cp -R "$PREFIX/include" "$headers"
# Keep the tracked bridge as the sole umbrella header for both flavors.
cp "$BRIDGE/include/CReelDeps.h" "$BRIDGE/include/module.modulemap" "$headers/"
for header in libavfilter/{avfilter,buffersink,buffersrc}.h libavutil/{dovi_meta,hdr_dynamic_metadata}.h; do
  [ -f "$headers/$header" ] || fail "Missing staged header: $header"
  grep -Fxq "#include <$header>" "$headers/CReelDeps.h" || fail "CReelDeps.h missing $header"
done
echo "#define PSYCHOFRAME_DEPS_IS_GPL $is_gpl" > "$headers/PsychoFrameConfig.h"

# Ship the implementation of the bridge with its module map, including reel_err_string etc.
unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min="$target" -O2 -fPIC \
  -I"$headers" -MD -MF "$stage/shim.d" -c "$BRIDGE/shim.c" -o "$stage/shim.o"
if grep -q /opt/homebrew "$stage/shim.d"; then fail "Unexpected Homebrew header"; fi
archive="$stage/lib$NAME.a"
xcrun libtool -static -no_warning_for_no_symbols -o "$archive" "$stage/shim.o" "${archives[@]}"
[ "$(xcrun lipo -archs "$archive")" = arm64 ] || fail "Expected only macOS arm64"

# FFmpeg configure can silently omit requested components when prerequisites are missing.
xcrun nm -gUj "$archive" > "$stage/symbols"
require_symbol() { grep -Fxq "_$1" "$stage/symbols" || fail "Missing $1"; }
require_symbol psychoframe_deps_is_gpl
require_symbol zimg_get_api_version
require_symbol avfilter_get_by_name
require_symbol avfilter_graph_config
for filter in zscale bwdif setpts detelecine fieldmatch decimate split fps dejudder format scale crop; do
  require_symbol "ff_vf_$filter"
done
require_symbol ff_af_aresample
for endpoint in vsrc_buffer vsink_buffer asrc_abuffer asink_abuffer; do
  require_symbol "ff_$endpoint"
done
for codec in h264 hevc av1 libdav1d vp9 ffv1 mpeg2video vc1 utvideo prores ass ssa srt subrip dvdsub pgssub; do
  require_symbol "ff_${codec}_decoder"
done
for format in matroska mpegps mpegts mov sup; do require_symbol "ff_${format}_demuxer"; done
for format in matroska mov mp4 mpegts; do require_symbol "ff_${format}_muxer"; done
if [ "$is_gpl" = 1 ]; then
  require_symbol ff_vf_pullup
  require_symbol ff_dvdvideo_demuxer
  require_symbol DVDOpen2
  require_symbol dvdnav_open2
  xcrun nm -guj "$PREFIX/lib/libdvdread.a" > "$stage/imports"
  grep -Fxq _dlopen "$stage/imports" || fail "Missing runtime DVD loader"
  if grep -q '^_dvdcss_' "$stage/imports"; then fail "Unexpected direct libdvdcss dependency"; fi
elif grep -Eq '^_(ff_vf_pullup|ff_dvdvideo_demuxer|DVDOpen|dvdnav_)' "$stage/symbols"; then
  fail "Unexpected GPL-only symbols in LGPL build"
fi

bundle="$NAME.xcframework"
xcodebuild -create-xcframework -library "$archive" -headers "$headers" -output "$stage/$bundle"
licenses="$stage/$bundle/Licenses"
mkdir -p "$licenses"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_LICENSES.md" "$licenses/"
cp "$BUILD/ffmpeg/COPYING.LGPLv2.1" "$BUILD/freetype/docs/FTL.TXT" "$licenses/"
for component in zimg libass dav1d harfbuzz fribidi; do
  cp "$BUILD/$component/COPYING" "$licenses/$component.txt"
done
if [ "$is_gpl" = 1 ]; then
  cp "$BUILD/ffmpeg/COPYING.GPLv3" "$BUILD/ffmpeg/COPYING.GPLv2" "$licenses/"
  for component in libdvdread libdvdnav; do
    cp "$BUILD/$component/COPYING" "$licenses/$component.txt"
  done
fi

zip="$NAME-$flavor.xcframework.zip"
ditto -c -k --norsrc --keepParent "$stage/$bundle" "$stage/$zip"
checksum="$(swift package compute-checksum "$stage/$zip")"
printf '%s  %s\n' "$checksum" "$zip" > "$stage/$zip.sha256"
if [ -d "$VENDOR/$bundle" ]; then mv "$VENDOR/$bundle" "$stage/previous"; fi
mv "$stage/$bundle" "$stage/$zip" "$stage/$zip.sha256" "$VENDOR/"
cat "$VENDOR/$zip.sha256"
