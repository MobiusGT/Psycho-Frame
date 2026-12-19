#!/usr/bin/env bash
# Builds PsychoFrameHarness and wraps it in build/PsychoFrameHarness.app.
# The bundle is a testing and inspection harness only, never a general-purpose media player.
# It registers nothing with LaunchServices and installs nothing; Finder discovers it on its own.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."
root=$PWD

usage() { echo "usage: $0 [--debug] [--scratch-path <dir>]" >&2; exit 2; }
config=release
scratch="${PSYCHOFRAME_HARNESS_SCRATCH:-${TMPDIR:-/tmp}/psycho-frame-harness-app}"
while (($#)); do
    case "$1" in
        --debug) config=debug ;;
        --scratch-path) (($# >= 2)) || usage; scratch=$2; shift ;;
        *) usage ;;
    esac
    shift
done

name=PsychoFrameHarness
app="$root/build/$name.app"
icon_source="$root/assets/icon-dark-512.png"
version=$(sed -n 's/.*public static let version: String = "\(.*\)".*/\1/p' Sources/PsychoFrame/PsychoFrame.swift)
short=${version%%-*}
build_number=$(git rev-list --count HEAD 2>/dev/null || echo 1)

test "$(uname -m)" = arm64 || { echo "Apple Silicon (arm64) only" >&2; exit 1; }
[[ "$short" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Cannot read PsychoFrame.version" >&2; exit 1; }
test -d vendor/PsychoFrameDeps.xcframework || {
    echo "Missing vendor/PsychoFrameDeps.xcframework (scripts/deps.sh, then scripts/package-xcframework.sh)" >&2
    exit 1
}
test -f "$icon_source" || { echo "Missing $icon_source" >&2; exit 1; }

build=(swift build -c "$config" --package-path Examples/PsychoFrameHarness --scratch-path "$scratch")
"${build[@]}" --product "$name"
bin="$("${build[@]}" --show-bin-path)/$name"
test -x "$bin"

# Assemble beside the target and move it in at the end, so a failed run never leaves half a bundle.
mkdir -p build
stage=$(mktemp -d "$root/build/.harness-app.XXXXXX")
trap 'rm -rf "$stage"' EXIT
contents="$stage/$name.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$bin" "$contents/MacOS/$name"
framework=PsychoFramePlaceboDeps.framework
mkdir -p "$contents/Frameworks" "$contents/Resources/vulkan/icd.d"
ditto "$(dirname "$bin")/$framework" "$contents/Frameworks/$framework"
install_name_tool -add_rpath '@executable_path/../Frameworks' "$contents/MacOS/$name"
sed "s|../../../Frameworks/|../../../Frameworks/$framework/Frameworks/|" \
    "$contents/Frameworks/$framework/Resources/vulkan/icd.d/libkosmickrisp_icd.json" \
    > "$contents/Resources/vulkan/icd.d/libkosmickrisp_icd.json"
printf 'APPL????' > "$contents/PkgInfo"

# The icon source is 512 px, so the set stops at 512 (no upscaled 512@2x).
iconset="$stage/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$icon_source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    if ((double <= 512)); then
        sips -z "$double" "$double" "$icon_source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    fi
done
iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"

purpose="Testing &amp; Inspection Harness Only"
cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$name</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.mobiusgt.PsychoFrameHarness</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>PsychoFrame Harness</string>
    <key>CFBundleDisplayName</key>
    <string>PsychoFrame Harness</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$short</string>
    <key>CFBundleVersion</key>
    <string>$build_number</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleGetInfoString</key>
    <string>$purpose. PsychoFrame $version. Not a general-purpose media player.</string>
    <key>NSHumanReadableCopyright</key>
    <string>$purpose. Not a general-purpose media player. See LICENSE and THIRD_PARTY_LICENSES.md.</string>
    <key>PsychoFrameHarnessPurpose</key>
    <string>$purpose: exercises the PsychoFrame library (geometry, subtitles, DVD, telemetry).</string>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
    <key>LSArchitecturePriority</key>
    <array>
        <string>arm64</string>
    </array>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <!-- Opts into Dark Mode; the harness also forces the dark appearance at launch. -->
    <key>NSRequiresAquaSystemAppearance</key>
    <false/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Video for Inspection</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <!-- Alternate: listed under Open With, never claims the default player. -->
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>org.matroska.mkv</string>
                <string>public.mpeg-4</string>
                <string>com.apple.quicktime-movie</string>
                <string>public.mpeg-2-transport-stream</string>
                <string>public.avchd-mpeg-2-transport-stream</string>
                <string>org.videolan.vob</string>
                <string>public.movie</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>DVD Disc Image</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.iso-image</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>DVD VIDEO_TS or Blu-ray BDMV Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.folder</string>
            </array>
        </dict>
        <dict>
            <!-- Subtitle and disc navigation UTIs differ between Macs, so these match by extension. -->
            <key>CFBundleTypeName</key>
            <string>Subtitle, DVD or Blu-ray Navigation File</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>ass</string>
                <string>ssa</string>
                <string>srt</string>
                <string>vtt</string>
                <string>ifo</string>
                <string>bup</string>
                <string>mpls</string>
            </array>
        </dict>
    </array>
    <key>UTImportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>org.matroska.mkv</string>
            <key>UTTypeDescription</key>
            <string>Matroska Video</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.movie</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>mkv</string>
                </array>
            </dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>org.videolan.vob</string>
            <key>UTTypeDescription</key>
            <string>DVD Video Object</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.movie</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>vob</string>
                </array>
            </dict>
        </dict>
    </array>
</dict>
</plist>
PLIST
plutil -lint "$contents/Info.plist"

# Ad-hoc seal the whole bundle (the linker signature covers only the executable).
codesign --force --deep -s - --timestamp=none "$stage/$name.app"
codesign --verify --deep --strict "$stage/$name.app"

rm -rf "$app"
mv "$stage/$name.app" "$app"
echo "$app ($config, PsychoFrame $version, build $build_number)"
