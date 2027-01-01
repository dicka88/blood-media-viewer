#!/bin/sh
# Builds "build/Media Viewer.app" (ad-hoc signed, for local use).
# `./build-app.sh --install` also copies it to /Applications.
set -eu
cd "$(dirname "$0")"
BLOOD="${BLOOD:-$HOME/.blood/toolchains/v0.0.30/blood}"
APP="${APP:-build/Media Viewer.app}"
"$BLOOD" build -o build/viewer
# Decoders for what macOS can not open; the first run downloads and builds FFmpeg.
codecs/build.sh
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Replace by rename: overwriting a running executable in place would crash it.
cp build/viewer "$APP/Contents/MacOS/new"
mv -f "$APP/Contents/MacOS/new" "$APP/Contents/MacOS/Media Viewer"
cp build/libcodecs.dylib "$APP/Contents/Frameworks/new"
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
  <key>CFBundleShortVersionString</key><string>0.6.1</string>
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
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $(date +%Y%m%d.%H%M)" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "built $APP"

if [ "${1:-}" = "--install" ]; then
    DEST="/Applications/Media Viewer.app"
    ditto "$APP" "$DEST"
    # Tell Finder about the file types, for "Open With".
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
    echo "installed $DEST"
fi
