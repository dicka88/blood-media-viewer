#!/bin/sh
# Downloads and builds the decoders that macOS lacks, as static libraries in
# ~/Library/Caches: FFmpeg (LGPL 2.1, decoding only, no network) and dav1d (BSD).
# They stay out of the package, as Blood reads every file in it.
# Run once per processor type; codecs/build.sh calls it when the libraries are missing.
# usage: build-libs.sh arm64|x86_64 OUT
set -eu
SELF=$(shasum -a 256 "$0" | cut -c1-64)
ARCH="$1"
OUT="$2"
mkdir -p "$OUT/src"
cd "$OUT"
# The Intel assembly needs nasm (brew install nasm). Without it the decoders
# work, but much slower.
ASM=true
if [ "$ARCH" = x86_64 ] && ! command -v nasm >/dev/null; then
    ASM=false
    echo "nasm is missing: the Intel decoders will be slow" >&2
fi
JOBS="${JOBS:-$(($(sysctl -n hw.ncpu) / 2))}"
export MACOSX_DEPLOYMENT_TARGET=15.0

FFMPEG=ffmpeg-9.1
DAV1D=dav1d-1.6.0

fetch() { # url sha256
    file="src/$(basename "$1")"
    [ -f "$file" ] || curl -fsSL -o "$file" "$1"
    echo "$2  $file" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $file" >&2; exit 1; }
    tar -xf "$file" -C src
}

fetch "https://ffmpeg.org/releases/$FFMPEG.tar.xz" 1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
fetch "https://downloads.videolan.org/pub/videolan/dav1d/1.6.0/$DAV1D.tar.xz" bf6e056c1260cd0de03bacc41a49c738809750c7c3544ec2629070dc512562b7

if [ ! -f lib/libdav1d.a ]; then
    python3 -m venv tools
    tools/bin/pip install --quiet meson ninja
    cat > cross.ini <<CROSS
[binaries]
c = ['clang', '-arch', '$ARCH']
ar = 'ar'
strip = 'strip'
nasm = 'nasm'
[host_machine]
system = 'darwin'
cpu_family = '$([ "$ARCH" = arm64 ] && echo aarch64 || echo x86_64)'
cpu = '$ARCH'
endian = 'little'
CROSS
    PATH="$OUT/tools/bin:$PATH" meson setup "src/$DAV1D/build" "src/$DAV1D" --prefix="$OUT" --libdir=lib --cross-file cross.ini \
        --buildtype=release --default-library=static -Denable_tools=false -Denable_tests=false -Denable_asm=$ASM
    PATH="$OUT/tools/bin:$PATH" ninja -j "$JOBS" -C "src/$DAV1D/build" install
fi

# What people still meet in files. Left out: old game, Flash and RealMedia codecs,
# audio-only formats, and what macOS opens in every container it is used in.
VIDEO="libdav1d av1 h264 hevc vp8 vp9 mpeg1video mpeg2video mpeg4 h263 msmpeg4v2 msmpeg4v3
    wmv1 wmv2 wmv3 vc1 flv theora mjpeg prores dnxhd cfhd ffv1 dvvideo jpeg2000 qtrle png rawvideo v210"
AUDIO="aac aac_latm ac3 eac3 dca truehd mlp mp2float mp3float opus vorbis flac alac wmav1 wmav2 wmapro
    amrnb amrwb adpcm_ms adpcm_ima_wav adpcm_ima_qt pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le
    pcm_s32be pcm_f32le pcm_f32be pcm_u8 pcm_s8 pcm_alaw pcm_mulaw pcm_bluray pcm_dvd s302m"
PICTURE="qoi dpx pcx jpegls fits sunrast xbm xpm xwd pam"
CONTAINER="matroska avi asf flv mov mpegps mpegts mpegvideo h264 hevc m4v vc1 obu av1 ivf ogg mxf dv nut
    yuv4mpegpipe mjpeg fits image_qoi_pipe image_dpx_pipe image_pcx_pipe image_jpegls_pipe
    image_sunrast_pipe image_xbm_pipe image_xpm_pipe image_xwd_pipe image_pam_pipe"
PARSER="aac aac_latm ac3 av1 dca dnxhd dpx dvaudio flac h263 h264 hevc jpeg2000 mjpeg mlp mpeg4video
    mpegaudio mpegvideo opus png qoi vc1 vorbis vp8 vp9 xbm xwd"
# The video unit of the chip does these, the processor the rest.
HARDWARE="av1 h264 hevc mpeg2 mpeg4 prores vp9"

pick() { # kind names...
    kind="$1"; shift
    for name in "$@"; do printf -- '--enable-%s=%s ' "$kind" "$name"; done
}
units=""
for name in $HARDWARE; do units="$units ${name}_videotoolbox"; done

cd "src/$FFMPEG"
# Playlists and manifests are left out: a file must not make the app open others.
# shellcheck disable=SC2046,SC2086
PKG_CONFIG_PATH="$OUT/lib/pkgconfig" PKG_CONFIG_LIBDIR="$OUT/lib/pkgconfig" ./configure --prefix="$OUT" \
    --enable-cross-compile --target-os=darwin --arch="$ARCH" --cc="clang -arch $ARCH" $([ $ASM = true ] || echo --disable-x86asm) \
    --enable-static --disable-shared --enable-pic --disable-programs --disable-doc --disable-debug \
    --disable-autodetect --disable-everything --disable-network --disable-avdevice --disable-avfilter \
    --enable-protocol=file --enable-videotoolbox --enable-zlib --enable-libdav1d \
    --optflags="${OPTIMIZE:--Os}" --extra-cflags="-fno-asynchronous-unwind-tables" \
    $(pick decoder $VIDEO $AUDIO $PICTURE) $(pick demuxer $CONTAINER) $(pick parser $PARSER) $(pick hwaccel $units)
make -j "$JOBS"
make install
echo "$SELF" > "$OUT/lib/made-by"
echo "built $OUT/lib"
