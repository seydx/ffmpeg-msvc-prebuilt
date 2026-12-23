#!/bin/bash
# Copyright (c) 2024 System233
# Copyright (c) 2025 seydx
#
# This software is released under the MIT License.
# https://opensource.org/licenses/MIT

HELP_MSG="Usage: build.sh <x86,amd64,arm,arm64> ...FF_ARGS"
set -e
source ./env.sh

if [ -z $BUILD_ARCH ]; then
    echo "$HELP_MSG" >&2
    exit 1
fi

shift 1 || true
FF_ARGS=$@

echo "Checking available dependencies in FFmpeg/configure..."
for dep in libharfbuzz libfreetype libjxl libvpx libwebp libass libopus libvorbis libdav1d libsvtav1 libmp3lame libfdk-aac libvpl libzimg libx264 libx265 whisper; do
    env_name="${dep//-/_}"
    env_var="ENABLE_${env_name^^}"

    # For configure check: use original dep name
    echo -n "Checking $dep... "
    if grep -q "enable-${dep}" FFmpeg/configure; then
        export ${env_var}=1
        echo "ENABLED (${env_var}=1)"
    else
        echo "not found in configure"
    fi
done

echo BUILD_ARCH=$BUILD_ARCH
echo FF_ARGS=$FF_ARGS

add_ffargs() {
    echo "Adding FFmpeg configure arg: $@"
    FF_ARGS="$FF_ARGS $@"
}

# Prints the first clang that can target NVPTX, in the short form FFmpeg's makefiles
# take (no spaces): LLVM's own Windows build (preinstalled on the GitHub runners),
# Visual Studio's bundled clang, then the one in PATH.
find_nvptx_clang() {
    local candidates=("C:/Program Files/LLVM/bin/clang.exe")
    [ -n "$VCINSTALLDIR" ] && candidates+=("$(cygpath -m "$VCINSTALLDIR")/Tools/Llvm/x64/bin/clang.exe")
    command -v clang >/dev/null 2>&1 && candidates+=("$(command -v clang)")
    local clang short
    for clang in "${candidates[@]}"; do
        clang=$(cygpath -u "$clang")
        [ -x "$clang" ] || continue
        "$clang" --print-targets 2>/dev/null | grep -q nvptx64 || continue
        # Without 8.3 names on the drive the path keeps its spaces
        short=$(cygpath -sm "$clang")
        [[ $short == *" "* ]] && continue
        echo "$short"
        return 0
    done
    return 1
}

apply-patch() {
    GIT_CMD="git -C $1 apply $(pwd)/patches/$2 --ignore-whitespace"
    if ! $GIT_CMD -R --check 2>/dev/null; then
        echo Apply $2 for $1
        $GIT_CMD
    else
        echo Skip $2 for $1
    fi
}

# Runs a dependency build step. The workflow runs this script twice: with DEPS_ONLY
# to build the dependencies into $INSTALL_PREFIX, which it caches, and with DEPS_READY
# once they are there (built or restored), to only collect their configure flags.
dep() {
    if [ -n "$DEPS_READY" ]; then
        echo "Skip $1 $2 (dependencies ready)"
    else
        "$@"
    fi
}

# Apply the jellyfin patch series of the FFmpeg checkout without the patches MSVC cannot build
source ./sources.sh
for patch in $PATCH_EXCLUDE; do
    grep -qxF "$patch" FFmpeg/debian/patches/series || { echo "Excluded patch $patch is not in the series" >&2; exit 1; }
done
grep -vxF "$(printf '%s\n' $PATCH_EXCLUDE)" FFmpeg/debian/patches/series > FFmpeg/debian/patches/series.msvc
cd FFmpeg
# A patch that does not apply fails the build; 2 means the series is already applied
QUILT_PATCHES=debian/patches QUILT_SERIES=series.msvc quilt push -a -v || [ $? -eq 2 ]
cd ..

# Apply patches
echo "Applying patches..."
dep apply-patch harfbuzz harfbuzz.patch
for patch in patches/ffmpeg-*.patch; do
    apply-patch FFmpeg "${patch#patches/}"
done

# ========================================
# Others
# ========================================

# zlib
dep ./build-cmake-dep.sh zlib -DZLIB_BUILD_EXAMPLES=OFF -DZLIB_BUILD_SHARED=OFF -DZLIB_BUILD_STATIC=ON
# zlib names its static lib "libzs.lib" with MSVC ("zs.lib" before 1.4), FFmpeg expects "z.lib"
# and CMake's FindZLIB "zlib.lib"
for lib in libzs.lib zs.lib; do
    if [ -f "$INSTALL_PREFIX/lib/$lib" ] && [ ! -f "$INSTALL_PREFIX/lib/z.lib" ]; then
        cp "$INSTALL_PREFIX/lib/$lib" "$INSTALL_PREFIX/lib/z.lib"
        cp "$INSTALL_PREFIX/lib/$lib" "$INSTALL_PREFIX/lib/zlib.lib"
    fi
done
add_ffargs "--enable-zlib"

# XZ/LZMA
dep ./build-cmake-dep.sh xz -DENABLE_NLS=OFF -DBUILD_TESTING=OFF
if [ -f "$INSTALL_PREFIX/lib/lzma.lib" ]; then
    cp "$INSTALL_PREFIX/lib/lzma.lib" "$INSTALL_PREFIX/lib/liblzma.lib"
fi
add_ffargs "--enable-lzma"

# win-iconv
dep ./build-cmake-dep.sh win-iconv
# For static linking, we need to ensure FFmpeg uses libiconv.lib (static) not iconv.lib (DLL import)
# Remove the DLL import library to force static linking
if [ -z "$DEPS_READY" ] && [ -f "$INSTALL_PREFIX/lib/iconv.lib" ] && [ -f "$INSTALL_PREFIX/lib/libiconv.lib" ]; then
    mv "$INSTALL_PREFIX/lib/iconv.lib" "$INSTALL_PREFIX/lib/iconv_dll.lib"
    cp "$INSTALL_PREFIX/lib/libiconv.lib" "$INSTALL_PREFIX/lib/iconv.lib"
fi
add_ffargs "--enable-iconv"

# libxml2
dep ./build-cmake-dep.sh libxml2 -DLIBXML2_WITH_ICONV=ON -DLIBXML2_WITH_LZMA=ON -DLIBXML2_WITH_ZLIB=ON -DLIBXML2_WITH_PYTHON=OFF -DLIBXML2_WITH_TESTS=OFF -DLIBXML2_WITH_PROGRAMS=OFF
# FFmpeg's pkg-config file says "-lxml2" which means it looks for xml2.lib
# But CMake builds libxml2s.lib (s for static)
if [ -f "$INSTALL_PREFIX/lib/libxml2s.lib" ]; then
    cp "$INSTALL_PREFIX/lib/libxml2s.lib" "$INSTALL_PREFIX/lib/xml2.lib"
    cp "$INSTALL_PREFIX/lib/libxml2s.lib" "$INSTALL_PREFIX/lib/libxml2.lib"
fi
add_ffargs "--enable-libxml2"

# ========================================
# Hardware
# ========================================

# Windows DirectX/D3D acceleration
add_ffargs "--enable-dxva2 --enable-d3d11va --enable-d3d12va"

# MediaFoundation
if [ "$BUILD_ARCH" == "arm64" ] || [ "$BUILD_ARCH" == "arm" ]; then
    echo "Enabling MediaFoundation for ARM"
    add_ffargs "--enable-mediafoundation"
fi

# NVIDIA
if [ "$BUILD_ARCH" != "arm64" ] && [ "$BUILD_ARCH" != "arm" ]; then
    dep ./build-nvcodec.sh
    add_ffargs "--enable-ffnvcodec --enable-cuda --enable-cuvid --enable-nvdec --enable-nvenc"

    # The CUDA filters (scale_cuda and others) are compiled to PTX with clang (cuda-llvm),
    # as in the Jellyfin builds: nvcc would need --enable-nonfree, which makes the
    # binaries non-redistributable. configure fails if this clang can't build them.
    if [ -z "$DEPS_ONLY" ]; then
        NVPTX_CLANG=$(find_nvptx_clang) || {
            echo "No clang with the NVPTX target found for the CUDA filters" >&2
            exit 1
        }
        echo "Compiling the CUDA filters with $NVPTX_CLANG"
        add_ffargs "--enable-cuda-llvm --nvcc=$NVPTX_CLANG"
    fi
fi

# OpenCL
add_ffargs "--enable-opencl"

# AMD AMF
if [ "$BUILD_ARCH" != "arm64" ] && [ "$BUILD_ARCH" != "arm" ]; then
    if [ -z "$DEPS_READY" ] && [ -d "AMF/amf/public/include" ]; then
        echo -e "\n[Build AMF headers]"
        mkdir -p "$INSTALL_PREFIX/include/AMF"
        cp -r AMF/amf/public/include/* "$INSTALL_PREFIX/include/AMF/"
    fi
    if [ -d "$INSTALL_PREFIX/include/AMF" ]; then
        add_ffargs "--enable-amf"
    fi
fi

# Intel QuickSync
if [ -n "$ENABLE_LIBVPL" ] && [ "$BUILD_ARCH" != "arm64" ] && [ "$BUILD_ARCH" != "arm" ]; then
    dep ./build-vpl.sh
    add_ffargs "--enable-libvpl"
fi

# Vulkan/Shaderc (built in workflow)
# Check for Vulkan-Shim (built in workflow)
if pkg-config --exists vulkan 2>/dev/null; then
    echo "Vulkan-Shim found via pkg-config, enabling Vulkan support in FFmpeg"
    add_ffargs "--enable-vulkan"
else
    echo "Vulkan-Shim not found, disabling Vulkan support in FFmpeg"
fi

# Check for shaderc (built in workflow)
if pkg-config --exists shaderc 2>/dev/null; then
    echo "shaderc found via pkg-config, enabling shaderc support in FFmpeg"
    add_ffargs "--enable-libshaderc"
else
    echo "shaderc not found, disabling shaderc support in FFmpeg"
fi

# ========================================
# Video Decoder/Encoder
# ========================================

# dav1d - AV1 decoder
if [ -n "$ENABLE_LIBDAV1D" ]; then
    echo -e "\n[Build dav1d]"
    add_ffargs "--enable-libdav1d"
fi

# SVT-AV1 - AV1 encoder
if [ -n "$ENABLE_LIBSVTAV1" ]; then
    # Disable assembly for ARM64 due to CMake/ASM compiler issues
    if [ "$BUILD_ARCH" == "arm64" ]; then
        SVT_ASM_FLAGS="-DCOMPILE_C_ONLY=ON"
    else
        SVT_ASM_FLAGS="-DENABLE_NASM=ON"
    fi

    dep ./build-cmake-dep.sh svt-av1 \
        -DBUILD_APPS=OFF \
        -DBUILD_DEC=OFF \
        -DBUILD_TESTING=OFF \
        $SVT_ASM_FLAGS
    add_ffargs "--enable-libsvtav1"
fi

# x265 - HEVC encoder
if [ -n "$ENABLE_LIBX265" ]; then
    dep apply-patch x265_git x265_git-static.patch

    X265_ARGS="-DSTATIC_LINK_CRT=ON"
    ENABLE_SHARED=OFF

    dep git -C x265_git fetch --tags
    dep ./build-cmake-dep.sh x265_git/source -DCMAKE_SYSTEM_NAME=Windows -DENABLE_SHARED=OFF -DENABLE_CLI=OFF $X265_ARGS
    add_ffargs "--enable-libx265"
fi

# x264 - H.264 encoder
if [ -n "$ENABLE_LIBX264" ]; then
    if [ "$BUILD_ARCH" == "arm64" ]; then
        X264_ARGS="--disable-asm"
    fi

    dep env INSTALL_TARGET=install-lib-static ./build-make-dep.sh x264 --enable-static $X264_ARGS
    add_ffargs "--enable-libx264"
fi

# ========================================
# Audio Decoder/Encoder
# ========================================

# LAME MP3 encoder
if [ -n "$ENABLE_LIBMP3LAME" ]; then
    echo -e "\n[Build LAME]"
    add_ffargs "--enable-libmp3lame"
fi

# FDK-AAC - AAC encoder
if [ -n "$ENABLE_LIBFDK_AAC" ]; then
    # The stripped sources lack headers their CMakeLists.txt lists
    dep apply-patch fdk-aac fdk-aac.patch
    dep ./build-cmake-dep.sh fdk-aac -DBUILD_PROGRAMS=OFF
    add_ffargs "--enable-libfdk-aac"
fi

# ========================================
# Video Codecs
# ========================================

# VP8/VP9 video codec
if [ -n "$ENABLE_LIBVPX" ]; then
    case $BUILD_ARCH in
    amd64) libvpx_target=x86_64-win64-vs17 ;;
    arm64) libvpx_target=arm64-win64-vs17 ;;
    esac

    LIBVPX_ARGS="--enable-static-msvcrt"
    dep apply-patch libvpx libvpx.patch
    dep env CFLAGS="" AS=yasm AR=lib ARFLAGS= CC=cl CXX=cl LD=link STRIP=false target= ./build-make-dep.sh libvpx --target=$libvpx_target --as=yasm --disable-optimizations --disable-dependency-tracking --disable-runtime-cpu-detect --disable-thumb --disable-neon --enable-external-build --disable-unit-tests --disable-decode-perf-tests --disable-encode-perf-tests --disable-tools --disable-examples $LIBVPX_ARGS
    add_ffargs "--enable-libvpx"
fi

# ========================================
# Audio Codecs
# ========================================

# Opus audio codec
if [ -n "$ENABLE_LIBOPUS" ]; then
    dep ./build-cmake-dep.sh opus -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF -DOPUS_STATIC_RUNTIME=ON
    add_ffargs "--enable-libopus"
fi

# Vorbis audio codec
if [ -n "$ENABLE_LIBVORBIS" ]; then
    # Build libogg first (dependency for libvorbis)
    dep ./build-cmake-dep.sh libogg -DBUILD_TESTING=OFF
    # Build libvorbis with libogg
    dep ./build-cmake-dep.sh libvorbis -DBUILD_TESTING=OFF
    add_ffargs "--enable-libvorbis"
fi

# ========================================
# IMAGE FORMATS
# ========================================

# JPEG XL
if [ -n "$ENABLE_LIBJXL" ]; then
    dep apply-patch libjxl libjxl.patch
    dep ./build-cmake-dep.sh openexr -DOPENEXR_INSTALL_TOOLS=OFF -DOPENEXR_BUILD_TOOLS=OFF -DBUILD_TESTING=OFF -DOPENEXR_IS_SUBPROJECT=ON
    dep ./build-cmake-dep.sh libjxl -DBUILD_TESTING=OFF -DJPEGXL_ENABLE_BENCHMARK=OFF -DJPEGXL_ENABLE_JNI=OFF -DJPEGXL_BUNDLE_LIBPNG=OFF -DJPEGXL_ENABLE_TOOLS=OFF -DJPEGXL_ENABLE_EXAMPLES=OFF -DJPEGXL_STATIC=ON
    add_ffargs "--enable-libjxl"
fi

# WebP image format
if [ -n "$ENABLE_LIBWEBP" ]; then
    dep ./build-cmake-dep.sh libwebp -DWEBP_BUILD_EXTRAS=OFF -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF
    add_ffargs "--enable-libwebp"
fi

# libzimg
if [ -n "$ENABLE_LIBZIMG" ]; then
    echo -e "\n[Build zimg]"
    add_ffargs "--enable-libzimg"
fi

# ========================================
# Other Libraries
# ========================================

# FreeType - Font rendering
if [ -n "$ENABLE_LIBFREETYPE" ]; then
    dep ./build-cmake-dep.sh freetype
    add_ffargs "--enable-libfreetype"
fi

# HarfBuzz - Text shaping
if [ -n "$ENABLE_LIBHARFBUZZ" ]; then
    dep ./build-cmake-dep.sh harfbuzz -DHB_HAVE_FREETYPE=ON
    add_ffargs "--enable-libharfbuzz"
fi

# libass - ASS/SSA subtitle rendering
if [ -n "$ENABLE_LIBASS" ]; then
    # apply-patch fribidi fribidi.patch
    dep ./build-libass.sh
    add_ffargs "--enable-libass"
fi

# Whisper.cpp
if [ -n "$ENABLE_WHISPER" ]; then
    add_ffargs "--enable-whisper"
fi

# ========================================
# Windows Native Features
# ========================================

add_ffargs "--enable-schannel"
add_ffargs "--enable-indev=dshow --enable-indev=gdigrab"

# ========================================
# Build FFmpeg
# ========================================

# The workflow caches the dependencies before FFmpeg is installed next to them
if [ -n "$DEPS_ONLY" ]; then
    exit 0
fi

./build-ffmpeg.sh FFmpeg $FF_ARGS
./reprefix.sh
