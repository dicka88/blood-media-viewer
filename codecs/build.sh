#!/bin/sh
# Builds build/libcodecs.dylib, which decodes what macOS itself can not open.
set -eu
cd "$(dirname "$0")/.."
LIB="${CODECS:-$HOME/Library/Caches/blood-media-viewer/codecs}"
mkdir -p build
# The libraries note which version of the script made them.
WANTED=$(shasum -a 256 codecs/build-libs.sh | cut -c1-64)
[ "$(cat "$LIB/lib/made-by" 2>/dev/null)" = "$WANTED" ] || codecs/build-libs.sh
OUT=build/libcodecs.dylib
[ $OUT -nt codecs/codecs.m ] && [ $OUT -nt codecs/codecs.h ] && [ $OUT -nt codecs/build.sh ] && [ $OUT -nt "$LIB/lib/made-by" ] && exit 0
clang -dynamiclib -fobjc-arc -O2 -Wall -Wextra -fvisibility=hidden -mmacosx-version-min=15.0 \
    -I"$LIB"/include codecs/codecs.m \
    "$LIB"/lib/libavformat.a "$LIB"/lib/libavcodec.a "$LIB"/lib/libswscale.a "$LIB"/lib/libswresample.a \
    "$LIB"/lib/libavutil.a "$LIB"/lib/libdav1d.a -lz \
    -framework AVFoundation -framework Accelerate -framework AudioToolbox -framework CoreAudio \
    -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework Foundation -framework QuartzCore -framework VideoToolbox \
    -Wl,-exported_symbol,_vc_api -Wl,-dead_strip -Wl,-x -install_name @rpath/libcodecs.dylib -o build/libcodecs.dylib
echo "built build/libcodecs.dylib"
