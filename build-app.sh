#!/bin/sh
# Builds "build/Media Viewer.app" (ad-hoc signed, for local use).
# `./build-app.sh --install` also copies it to /Applications.
set -eu
cd "$(dirname "$0")"
BLOOD="${BLOOD:-$HOME/.blood/toolchains/v0.0.28/blood}"
APP="${APP:-build/Media Viewer.app}"
"$BLOOD" build -o build/viewer
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Replace by rename: overwriting a running executable in place would crash it.
cp build/viewer "$APP/Contents/MacOS/new"
mv -f "$APP/Contents/MacOS/new" "$APP/Contents/MacOS/Media Viewer"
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
  <key>CFBundleShortVersionString</key><string>0.5.0</string>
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
