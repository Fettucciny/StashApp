#!/bin/bash
# Builds the parts of FFmpeg the app uses (reading container files over http(s), decoding audio)
# as static libraries for iOS arm64, from the official source, into vendor/ffmpeg.
# Video is decoded by the phone's own hardware decoder, not by FFmpeg.
# CI caches the result; it is rebuilt when this script changes.
set -euo pipefail

VERSION=7.1.1
SHA256=733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/vendor/ffmpeg"
WORK="${TMPDIR:-/tmp}/ffmpeg-build"

if [ -f "$OUT/lib/libavformat.a" ]; then
  echo "FFmpeg already built in $OUT"
  exit 0
fi

rm -rf "$WORK" && mkdir -p "$WORK" && cd "$WORK"
curl -sSL -o ffmpeg.tar.xz "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"
echo "$SHA256  ffmpeg.tar.xz" | shasum -a 256 -c -
tar xf ffmpeg.tar.xz
cd "ffmpeg-$VERSION"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos -f clang)"
FLAGS="-arch arm64 -miphoneos-version-min=17.0 -isysroot $SDK"

./configure \
  --prefix="$OUT" \
  --target-os=darwin --arch=arm64 --enable-cross-compile \
  --cc="$CC" --sysroot="$SDK" \
  --extra-cflags="$FLAGS" --extra-ldflags="$FLAGS" \
  --enable-static --disable-shared --enable-pic \
  --disable-programs --disable-doc --disable-debug \
  --disable-avdevice --disable-avfilter --disable-swscale --disable-postproc \
  --disable-everything \
  --disable-videotoolbox --disable-audiotoolbox \
  --disable-bzlib --disable-lzma --disable-iconv --disable-xlib --disable-sdl2 \
  --enable-zlib \
  --enable-network --enable-securetransport \
  --enable-protocol=file,http,https,tcp,tls \
  --enable-demuxer=matroska,mov,avi,flv,asf,mpegts,mpegps \
  --enable-parser=h264,hevc,aac,aac_latm,ac3,dca,flac,opus,vorbis,mpegaudio,mlp \
  --enable-decoder=h264,hevc \
  --enable-decoder=aac,aac_latm,ac3,eac3,dca,truehd,mlp,flac,opus,vorbis,mp3,mp2,alac \
  --enable-decoder=pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_f32le,pcm_u8,pcm_bluray,pcm_dvd \
  --enable-decoder=wmav1,wmav2,wmapro,wmalossless \
  > configure.log 2>&1 || { tail -40 ffbuild/config.log; exit 1; }

make -j"$(sysctl -n hw.ncpu)" > make.log 2>&1 || { grep -E "error" make.log | head -40; exit 1; }
make install > /dev/null
ls -la "$OUT/lib"
