#!/bin/sh
# Builds "build/Media Viewer.app" for this Mac (ad-hoc signed, for local use).
# `./build-app.sh --install` also copies it to /Applications.
# `./build-app.sh --release` builds one app for Apple silicon and one for Intel, and zips them.
# ARCHS="arm64 x86_64" ./build-app.sh builds a single app that runs on both.
set -eu
cd "$(dirname "$0")"
VERSION=0.7.0
if [ "${1:-}" = "--release" ]; then
    for arch in arm64 x86_64; do
        ARCHS=$arch APP="build/$arch/Media Viewer.app" ./build-app.sh
        name=$([ $arch = arm64 ] && echo apple-silicon || echo intel)
        zip="build/Media-Viewer-$VERSION-macos-$name.zip"
        rm -f "$zip"
        ditto -c -k --keepParent "build/$arch/Media Viewer.app" "$zip"
        echo "built $zip"
    done
    exit 0
fi
BLOOD="${BLOOD:-$HOME/.blood/toolchains/v0.0.30/blood}"
APP="${APP:-build/Media Viewer.app}"
# Not `uname -m`, which says x86_64 in a terminal that runs through Rosetta.
NATIVE=$([ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ] && echo arm64 || echo x86_64)
export ARCHS="${ARCHS:-$NATIVE}"
# Decoders for what macOS can not open; the first run downloads and builds FFmpeg.
codecs/build.sh
viewers=""
decoders=""
for arch in $ARCHS; do
    "$BLOOD" build --target "$arch-apple-macosx15.0" -o "build/viewer-$arch"
    viewers="$viewers build/viewer-$arch"
    decoders="$decoders build/libcodecs-$arch.dylib"
done
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Replace by rename: overwriting a running executable in place would crash it.
# shellcheck disable=SC2086
lipo -create $viewers -output "$APP/Contents/MacOS/new"
mv -f "$APP/Contents/MacOS/new" "$APP/Contents/MacOS/Media Viewer"
# shellcheck disable=SC2086
lipo -create $decoders -output "$APP/Contents/Frameworks/new"
codesign --force --sign - "$APP/Contents/Frameworks/new"
mv -f "$APP/Contents/Frameworks/new" "$APP/Contents/Frameworks/libcodecs.dylib"
cp codecs/LICENSES.txt "$APP/Contents/Resources/LICENSES.txt"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Media Viewer</string>
  <key>CFBundleDisplayName</key><string>Media Viewer</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>local.blood.media-viewer</string>
  <key>CFBundleExecutable</key><string>Media Viewer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>NSDesktopFolderUsageDescription</key><string>To show the pictures, videos and PDFs on your desktop.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>To show the pictures, videos and PDFs in your Documents folder.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>To show the pictures, videos and PDFs in your Downloads folder.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>To show the pictures, videos and PDFs on this disk.</string>
  <key>NSNetworkVolumesUsageDescription</key><string>To show the pictures, videos and PDFs on this server.</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Image, video or PDF</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.image</string>
        <string>public.movie</string>
        <string>com.adobe.pdf</string>
        <string>public.folder</string>
      </array>
    </dict>
  </array>
  <key>UTImportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>org.qoiformat.qoi</string>
      <key>UTTypeDescription</key><string>QOI image</string>
      <key>UTTypeConformsTo</key><array><string>public.image</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>qoi</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>net.sourceforge.pcx</string>
      <key>UTTypeDescription</key><string>PCX image</string>
      <key>UTTypeConformsTo</key><array><string>public.image</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>pcx</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.smpte.dpx</string>
      <key>UTTypeDescription</key><string>DPX image</string>
      <key>UTTypeConformsTo</key><array><string>public.image</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>dpx</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>gov.nasa.gsfc.fits</string>
      <key>UTTypeDescription</key><string>FITS image</string>
      <key>UTTypeConformsTo</key><array><string>public.image</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>fits</string><string>fit</string><string>fts</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>org.matroska.mkv</string>
      <key>UTTypeDescription</key><string>Matroska video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>mkv</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>org.webmproject.webm</string>
      <key>UTTypeDescription</key><string>WebM video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>webm</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.microsoft.windows-media-wmv</string>
      <key>UTTypeDescription</key><string>Windows Media video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>wmv</string><string>asf</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.adobe.flash.video</string>
      <key>UTTypeDescription</key><string>Flash video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>flv</string><string>f4v</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>org.xiph.ogg-video</string>
      <key>UTTypeDescription</key><string>Ogg video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>ogv</string><string>ogm</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>org.smpte.mxf</string>
      <key>UTTypeDescription</key><string>MXF video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>mxf</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>com.divx.divx</string>
      <key>UTTypeDescription</key><string>DivX video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>divx</string><string>xvid</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>local.blood.media-viewer.video</string>
      <key>UTTypeDescription</key><string>Video</string>
      <key>UTTypeConformsTo</key><array><string>public.movie</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>nut</string><string>y4m</string><string>ivf</string></array></dict>
    </dict>
  </array>
</dict></plist>
PLIST
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $(date +%Y%m%d.%H%M)" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "built $APP"

if [ "${1:-}" = "--install" ]; then
    DEST="/Applications/Media Viewer.app"
    # Swapped as a whole, so that a copy that is running keeps its own files.
    rm -rf "$DEST.new"
    ditto "$APP" "$DEST.new"
    rm -rf "$DEST"
    mv "$DEST.new" "$DEST"
    # Tell Finder about the file types, for "Open With".
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
    echo "installed $DEST"
fi
