#!/usr/bin/env bash
# Build dependencies in a disposable directory. No SDK installation or system pkg-config paths.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
[[ $(uname -m) == arm64 && $(uname -s) == Darwin ]]
work=$(mktemp -d /tmp/pf-placebo-native.XXXXXX)
log="$work.log"
trap 'rm -rf "$work"; rm -f "$log"' EXIT
cd "$work"
fetch() {
    curl --fail --silent --show-error --location --retry 3 "$1" -o "$2"
    echo "$3  $2" | shasum -a 256 -c -
}
build() {
    fetch https://codeload.github.com/haasn/libplacebo/tar.gz/refs/tags/v7.387.0 pl.tgz f9e62d3774a9c4cfd198ec3abaa88294aaade2e31c04d5ab02bcf4abc98b1df5
    fetch https://codeload.github.com/Cyan4973/xxHash/tar.gz/refs/tags/v0.8.3 xx.tgz aae608dfe8213dfd05d909a57718ef82f30722c392344583d3f39050c7f29a80
    fetch https://sdk.lunarg.com/sdk/download/1.4.370.0/mac/vulkansdk-macos-1.4.370.0.zip sdk.zip 9129b49478ec1712354b67b48bc862875cde6616eb8477a994c41b3d8aac8348
    mkdir notices
    fetch https://raw.githubusercontent.com/KhronosGroup/Vulkan-Loader/vulkan-sdk-1.4.370.0/LICENSE.txt notices/Vulkan-Loader.txt 43c0a37e6a0fa7ff3c843b3ec5a4fac84b712558ddac103fbd4c1649662a9ece
    fetch https://raw.githubusercontent.com/KhronosGroup/SPIRV-Headers/vulkan-sdk-1.4.370.0/LICENSE notices/SPIRV-Headers.txt ea43b1de38a6f90c488800d66dec1ed671e68cda530266bc96951fb5b6307613
    fetch https://raw.githubusercontent.com/KhronosGroup/Vulkan-Headers/vulkan-sdk-1.4.370.0/LICENSE.md notices/Vulkan-Headers.txt 95ad366d23fadf701d355bc45fb8b82ae2d700239471d35d41286ac3b08ff903
    fetch https://raw.githubusercontent.com/KhronosGroup/glslang/vulkan-sdk-1.4.370.0/LICENSE.txt notices/glslang.txt 17e70c676e1521ff3e4686f04a2053d93a7e28a33be8de7ec37ab0ff72feb677
    fetch https://raw.githubusercontent.com/KhronosGroup/SPIRV-Tools/vulkan-sdk-1.4.370.0/LICENSE notices/SPIRV-Tools.txt 7d52847928f607914a1218a7afd40d8d0fe1570dcf094205c276c8aa52d5a816
    fetch https://raw.githubusercontent.com/LunarG/KosmicKrisp/vulkan-sdk-1.4.370.0/docs/license.rst notices/KosmicKrisp.txt 0d1a0472ecc81830e75c20d59b0ea02841e3db21255e0ebad97ab682c54d6615
    fetch https://raw.githubusercontent.com/google/shaderc/a990be083b48bd2357fe0c2db553ca92ac125494/LICENSE notices/shaderc.txt c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4
    fetch https://raw.githubusercontent.com/LunarG/KosmicKrisp/vulkan-sdk-1.4.370.0/licenses/MIT notices/Mesa.txt 323c587d0ccf10e376f8bf9a7f31fb4ca6078105194b42e0b1e0ee2bc9bde71f
    tar xf pl.tgz
    tar xf xx.tgz
    ditto -xk sdk.zip sdk
    # Verified Qt installer payload. Extract only the SDK's embedded macOS 7z archive.
    python3 - <<'PY'
import glob, mmap, struct
with open(glob.glob('sdk/*.app/Contents/Resources/installer.dat')[0], 'rb') as file:
    data = mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ)
    start = 2021611
    assert data[start:start+6] == b'7z\xbc\xaf\x27\x1c'
    end = start + 32 + sum(struct.unpack_from('<QQ', data, start + 12))
    with open('mac.7z', 'wb') as archive:
        archive.write(data[start:end])
PY
    tar xf mac.7z macOS/include macOS/lib/libvulkan.1.4.370.dylib macOS/lib/libshaderc_combined.a \
        macOS/lib/libvulkan_kosmickrisp.dylib macOS/share/vulkan
    echo '51246d366a6ddef00b8342ad9cb8e2a4da8bd043d9b6f1552ab4da8c08e93a26  macOS/lib/libshaderc_combined.a' | shasum -a 256 -c -
    python3 -m venv env
    env/bin/pip install Jinja2==3.1.6 MarkupSafe==3.0.4
    export PYTHONPATH=$(env/bin/python -c 'import site; print(site.getsitepackages()[0])')
    export MACOSX_DEPLOYMENT_TARGET=27.0 PKG_CONFIG_LIBDIR="$PWD/pc" PKG_CONFIG_PATH=""
    mkdir pc
    cp xxHash-0.8.3/xxhash.h macOS/include/
    # Meson only needs compile flags here. Link the pinned archives in the packaging step.
    for dep in shaderc vulkan libxxhash; do
        case "$dep" in
            shaderc) version=2026.5-rc1 ;;
            vulkan) version=1.4.370 ;;
            libxxhash) version=0.8.3 ;;
        esac
        cat > "pc/$dep.pc" <<PC
Name: $dep
Description: Isolated headers for static build
Version: $version
includedir=$PWD/macOS/include
Cflags: -I$PWD/macOS/include
PC
    done
    meson setup obj libplacebo-7.387.0 --prefix="$PWD/prefix" --buildtype=release --default-library=static --wrap-mode=nofallback \
        -Dvulkan-registry="$PWD/macOS/share/vulkan/registry/vk.xml" -Dvk-proc-addr=enabled \
        -Ddovi=enabled -Dlibdovi=disabled -Dvulkan=enabled -Dshaderc=enabled -Dxxhash=enabled \
        -Dopengl=disabled -Dd3d11=disabled -Ddemos=false -Dtests=false -Dlcms=disabled -Dunwind=disabled -Dglslang=disabled
    meson install -C obj
    "$root/scripts/package-placebo-xcframework.sh" "$PWD"
}
trap 'tail -n 40 "$log" >&3' ERR
exec 3>&2
set -E
build >"$log" 2>&1
echo "Built vendor/PsychoFramePlaceboDeps.xcframework"
