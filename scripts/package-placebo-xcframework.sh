#!/usr/bin/env bash
# Package the private static build and SDK runtimes as one relocatable macOS framework.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "${1:?Pass the scratch prefix from placebo-deps.sh}"
name=PsychoFramePlaceboDeps
stage=$(mktemp -d "$PWD/package.XXXXXX")
framework="$stage/$name.framework"
ver="$framework/Versions/A"
mkdir -p "$ver"/{Headers,Frameworks,Resources/vulkan/icd.d,Resources/Licenses}
ln -s A "$framework/Versions/Current"
for item in "$name" Headers Resources Frameworks; do
    ln -s "Versions/Current/$item" "$framework/$item"
done
headers=prefix/include/libplacebo
grep -qx '#define PL_HAVE_DOVI 1' "$headers/config.h"
grep -q 'bool nlq_active;' "$headers/colorspace.h"
grep -q 'struct pl_frame \*enhancement_layer;' "$headers/renderer.h"
grep -q 'void pl_renderer_reset(' "$headers/renderer.h"
cp -R "$headers" "$ver/Headers/"
mkdir "$ver/Headers/vulkan"
cp macOS/include/vulkan/*.h "$ver/Headers/vulkan/"
cp -R macOS/include/vk_video "$ver/Headers/vulkan/"
find "$ver/Headers/libplacebo" -name '*.h' -exec sed -i '' -E "s|<(libplacebo/)|<$name/\\1|g" {} +
sed -i '' "s|<vulkan/vulkan.h>|<$name/vulkan/vulkan.h>|" "$ver/Headers/libplacebo/vulkan.h"
cp notices/*.txt "$ver/Resources/Licenses/"
cp libplacebo-7.387.0/LICENSE "$ver/Resources/Licenses/libplacebo.txt"
cp xxHash-0.8.3/LICENSE "$ver/Resources/Licenses/xxhash.txt"
cp "$root/THIRD_PARTY_LICENSES.md" "$ver/Resources/Licenses/"
for lib in libvulkan.1.4.370.dylib libvulkan_kosmickrisp.dylib; do
    out="$ver/Frameworks/${lib/1.4.370/1}"
    if [[ $(lipo -archs "macOS/lib/$lib") == arm64 ]]; then
        cp "macOS/lib/$lib" "$out"
    else
        lipo "macOS/lib/$lib" -thin arm64 -output "$out"
    fi
    otool -D "$out" | grep -Fx "@rpath/$(basename "$out")"
    codesign --force -s - "$out"
done
sed 's|../../../lib/|../../../Frameworks/|' macOS/share/vulkan/icd.d/libkosmickrisp_icd.json \
    > "$ver/Resources/vulkan/icd.d/libkosmickrisp_icd.json"
clang++ -dynamiclib -arch arm64 -mmacosx-version-min=27.0 -install_name "@rpath/$name.framework/Versions/A/$name" \
    -Wl,-rpath,@loader_path/Frameworks -Wl,-force_load,prefix/lib/libplacebo.a \
    macOS/lib/libshaderc_combined.a "$ver/Frameworks/libvulkan.1.dylib" -o "$ver/$name"
cat > "$ver/Resources/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.mobiusgt.$name</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>7.387.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
<key>MinimumOSVersion</key><string>27.0</string>
</dict></plist>
PLIST
codesign --force -s - "$framework"
xcodebuild -create-xcframework -framework "$framework" -output "$stage/$name.xcframework"
# Generated local ignore keeps the optional artifact out of Git on any checkout.
echo '*' > "$stage/$name.xcframework/.gitignore"
mkdir -p "$root/vendor"
rm -rf "$root/vendor/$name.xcframework"
mv "$stage/$name.xcframework" "$root/vendor/"
