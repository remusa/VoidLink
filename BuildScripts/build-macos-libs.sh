#!/bin/bash
# Builds the macOS (Mac Catalyst, arm64) static libraries the VoidLink app target
# links against on macOS: libavcodec/libavformat/libavutil (FFmpeg), libSDL2, libopus.
#
# Catalyst binaries use the ios-macabi target triple, so the libraries must be
# built with -target arm64-apple-ios14.0-macabi (matching the app's
# IPHONEOS_DEPLOYMENT_TARGET = 14.0) -- plain macOS objects do not link.
#
# Output goes to libs/{FFmpeg,SDL2,opus}/lib/macOS/ (gitignored; rebuilt by CI).
# Versions are pinned to the closest upstream releases matching the checked-in
# headers in libs/: FFmpeg 6.1 (libavcodec 60.31 vs headers 60.32 -- minor bump,
# additions only), SDL 2.32.10 (headers say 2.31.0, a dev snapshot between
# 2.30 and 2.32; 2.32 is a symbol superset), opus 1.5.2.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-/tmp/voidlink-macos-libs}"
JOBS="$(sysctl -n hw.nocpu 2>/dev/null || echo 4)"
TARGET="arm64-apple-ios14.0-macabi"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
export CC="clang -target ${TARGET} -isysroot ${SDK_PATH}"
export CXX="clang++ -target ${TARGET} -isysroot ${SDK_PATH}"
export CFLAGS="-O2"
export CXXFLAGS="-O2"

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

# ---------------------------------------------------------------- FFmpeg
if [ ! -d ffmpeg-6.1 ]; then
  git clone --depth 1 -b release/6.1 https://github.com/FFmpeg/FFmpeg.git ffmpeg-6.1
fi
cd ffmpeg-6.1
# Minimal component set: VideoDecoderRenderer only needs the AV1 CBS API
# (ff_cbs_*), avio dyn-buf and ff_isom_write_av1c (movenc). Everything else
# is dead weight in the app binary.
[ -f ffbuild/config.mak ] && make distclean >/dev/null 2>&1 || true
# --extra-cflags carries the macabi -target AFTER configure's own -arch flag:
# clang's -arch resets the target triple to the host (darwin), so a -target in
# $CC alone silently produces plain-macOS objects that won't link for Catalyst.
./configure \
  --prefix="$BUILD_DIR/stage-ffmpeg" \
  --target-os=darwin --arch=arm64 \
  --extra-cflags="-target ${TARGET}" \
  --extra-ldflags="-target ${TARGET}" \
  --enable-static --disable-shared \
  --disable-programs --disable-doc --disable-network \
  --disable-avdevice --disable-avfilter --disable-postproc --disable-swscale \
  --disable-videotoolbox --disable-audiotoolbox \
  --disable-everything \
  --enable-decoder=av1 --enable-parser=av1 \
  --enable-muxer=mov,mp4 --enable-protocol=file
make -j"$JOBS"
make install
mkdir -p "$REPO_ROOT/libs/FFmpeg/lib/macOS"
cp "$BUILD_DIR/stage-ffmpeg/lib/libavcodec.a" \
   "$BUILD_DIR/stage-ffmpeg/lib/libavformat.a" \
   "$BUILD_DIR/stage-ffmpeg/lib/libavutil.a" \
   "$REPO_ROOT/libs/FFmpeg/lib/macOS/"
cd "$BUILD_DIR"

# ---------------------------------------------------------------- SDL2
if [ ! -d SDL-2.32.10 ]; then
  git clone --depth 1 -b release-2.32.10 https://github.com/libsdl-org/SDL.git SDL-2.32.10
fi
# Catalyst (macabi) builds need the iOSSupport frameworks (UIKit & friends)
# on the search path explicitly when compiling outside Xcode.
IOSUPPORT="${SDK_PATH}/System/iOSSupport"
cmake -S SDL-2.32.10 -B sdl-build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS="-target ${TARGET} -isysroot ${SDK_PATH} -F${IOSUPPORT}/System/Library/Frameworks -Wno-error=implicit-function-declaration" \
  -DCMAKE_CXX_FLAGS="-target ${TARGET} -isysroot ${SDK_PATH} -F${IOSUPPORT}/System/Library/Frameworks" \
  -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_TEST_LIBRARY=OFF \
  -DSDL_OPENGL=OFF -DSDL_OPENGLES=OFF -DSDL_METAL=OFF -DSDL_VULKAN=OFF -DSDL_GPU=OFF \
  -DSDL_VIDEO=OFF \
  -DSDL_JOYSTICK=OFF -DSDL_HAPTIC=OFF -DSDL_HIDAPI=OFF -DSDL_SENSOR=OFF -DSDL_GAMECONTROLLER=OFF
cmake --build sdl-build -j"$JOBS"
# SDL.c (built for macabi) calls SDL_IsIPad(), which lives in SDL's UIKit video
# driver -- excluded above (VIDEO=OFF; the app never calls SDL_IsTablet).
# Append a one-function stub so the archive is self-contained.
printf 'typedef unsigned char SDL_bool_t;\nSDL_bool_t SDL_IsIPad(void) { return 0; }\n' > sdl_isipad_stub.c
$CC -c sdl_isipad_stub.c -o sdl_isipad_stub.o
ar rcs sdl-build/libSDL2.a sdl_isipad_stub.o
ranlib sdl-build/libSDL2.a
mkdir -p "$REPO_ROOT/libs/SDL2/lib/macOS"
cp sdl-build/libSDL2.a "$REPO_ROOT/libs/SDL2/lib/macOS/"

# ---------------------------------------------------------------- opus
if [ ! -f opus-1.5.2.tar.gz ]; then
  curl -sL -o opus-1.5.2.tar.gz https://github.com/xiph/opus/releases/download/v1.5.2/opus-1.5.2.tar.gz
fi
rm -rf opus-1.5.2
tar xzf opus-1.5.2.tar.gz
cd opus-1.5.2
./configure --prefix="$BUILD_DIR/stage-opus" \
  --build=arm64-apple-darwin --host=arm64-apple-darwin \
  --disable-shared --enable-static
make -j"$JOBS"
make install
mkdir -p "$REPO_ROOT/libs/opus/lib/macOS"
cp "$BUILD_DIR/stage-opus/lib/libopus.a" "$REPO_ROOT/libs/opus/lib/macOS/"

# Self-check: fail here (with diagnostics) rather than at app link time.
for lib in \
  "$REPO_ROOT/libs/FFmpeg/lib/macOS/libavcodec.a" \
  "$REPO_ROOT/libs/FFmpeg/lib/macOS/libavformat.a" \
  "$REPO_ROOT/libs/FFmpeg/lib/macOS/libavutil.a" \
  "$REPO_ROOT/libs/SDL2/lib/macOS/libSDL2.a" \
  "$REPO_ROOT/libs/opus/lib/macOS/libopus.a"; do
  ls -lh "$lib"
  lipo -info "$lib"
done
echo "macOS libs built into $REPO_ROOT/libs/{FFmpeg,SDL2,opus}/lib/macOS"
