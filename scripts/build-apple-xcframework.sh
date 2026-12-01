#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
output="${1:-$PWD/dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

# Build in a clean copy so stale objects from another SDK cannot enter a slice.
source_ref="${2:-HEAD}"
git archive "$source_ref" | tar -xf - -C "$staging"
git rev-parse "$source_ref^{commit}" > "$output/SOURCE_COMMIT"
cd "$staging"
# Match Provenance's SwiftPM source build and compiler definitions.
cat > Apple.mk <<'MAKE'
include Makefile
OBJECTS += src/pngwrite.o src/script.o
$(TARGET): src/pngwrite.o src/script.o
CFLAGS += -D__LIBRETRO__=1
CXXFLAGS += -D__LIBRETRO__=1 -std=gnu++17
MAKE

create_args=()
build_slice() {
    local sdk="$1" triple="$2" slice="$3" sysroot archive
    sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    mkdir -p "$slice"
    archive="$PWD/$slice/libep128emu.a"
    local build=(make -f Apple.mk platform=osx
        ARCHFLAGS="-target $triple -isysroot $sysroot"
        CC="$(xcrun --sdk "$sdk" --find clang)"
        CXX="$(xcrun --sdk "$sdk" --find clang++)"
        AR="$(xcrun --sdk "$sdk" --find ar)"
        STATIC_LINKING=1 TARGET="$archive")
    "${build[@]}" clean
    "${build[@]}" -j"$(sysctl -n hw.ncpu)"
    # Link every object to catch unresolved symbols and check the libretro ABI.
    xcrun --sdk "$sdk" clang++ -target "$triple" -isysroot "$sysroot" -dynamiclib \
        -Wl,-force_load,"$archive" -lz -o "$slice/probe.dylib"
    xcrun nm -gU "$slice/probe.dylib" | awk '{print $NF}' > "$slice/exports"
    for symbol in api_version init deinit set_environment set_video_refresh set_audio_sample \
        set_audio_sample_batch set_input_poll set_input_state get_system_info get_system_av_info \
        set_controller_port_device reset run serialize_size serialize unserialize cheat_reset cheat_set \
        load_game load_game_special unload_game get_region get_memory_data get_memory_size; do
        grep -Fxq "_retro_$symbol" "$slice/exports"
    done
}

mkdir include
cp core/libretro.h include/
cat > include/module.modulemap <<'MODULEMAP'
module libep128emu {
    header "libretro.h"
    link "c++"
    link "z"
    export *
}
MODULEMAP
for spec in 'iphoneos arm64-apple-ios17.0 ios' \
    'iphonesimulator arm64-apple-ios17.0-simulator ios-simulator-arm64' \
    'appletvos arm64-apple-tvos17.0 tvos' \
    'appletvsimulator arm64-apple-tvos17.0-simulator tvos-simulator-arm64' \
    'macosx arm64-apple-macos14.0 macos-arm64' \
    'macosx x86_64-apple-macos14.0 macos-x86_64' \
    'iphonesimulator x86_64-apple-ios17.0-simulator ios-simulator-x86_64' \
    'appletvsimulator x86_64-apple-tvos17.0-simulator tvos-simulator-x86_64'; do
    read -r sdk triple slice <<< "$spec"
    build_slice "$sdk" "$triple" "$slice"
done
for slice in ios-simulator tvos-simulator macos; do
    mkdir "$slice"
    xcrun lipo -create "$slice-arm64/libep128emu.a" "$slice-x86_64/libep128emu.a" -output "$slice/libep128emu.a"
done
for slice in ios ios-simulator tvos tvos-simulator macos; do
    create_args+=(-library "$PWD/$slice/libep128emu.a" -headers "$PWD/include")
done
xcodebuild -create-xcframework "${create_args[@]}" -output "$PWD/libep128emu.xcframework"
cp COPYING libep128emu.xcframework/
ditto -c -k --keepParent libep128emu.xcframework "$output/libep128emu.xcframework.zip"
(cd "$output" && shasum -a 256 libep128emu.xcframework.zip SOURCE_COMMIT > SHA256SUMS)
