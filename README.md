# Media Viewer

A small, fast photo, video and PDF viewer for macOS, written in [Blood](https://blood-lang.org) and drawn with Metal. It is meant as a lightweight alternative to Preview for looking through a folder.

![Main window](docs/screenshots/main.png)

## Features

- **Folder browsing:** open a file or a folder (or drag it onto the window) and step through everything in it, with or without its subfolders. New, changed and deleted files show up by themselves, and each folder opens at the file you saw last
- **Grid:** all files as thumbnails (G); click one to open it
- **Sort and rate:** sort by name, date or size; give 1 to 5 stars, show only the files with enough stars, then move or copy all of those to a folder. Stars are saved as Finder tags (`★★★`), and a move can be undone
- **Pictures:** JPEG, PNG, HEIC/HEIF, AVIF, JPEG XL, GIF, WebP and APNG (animated too), SVG, TIFF, BMP, JPEG 2000, PSD, AI, ICO, ICNS, TGA, EXR, HDR, DDS, KTX, DICOM, FITS, DPX, PCX, QOI, PNM and others, and the camera RAW formats macOS knows (DNG, CR2, CR3, NEF, ARW, RAF, ORF, RW2 and more)
- **Videos:** MP4, MOV, M4V, MKV, WebM, AVI, WMV, FLV, MPEG, VOB, TS, MTS/M2TS, 3GP, OGV, DV, MXF and others, with codecs such as H.264, HEVC, AV1, VP8, VP9, MPEG-1/2/4, WMV, ProRes, DNxHD, AAC, AC-3, Opus, Vorbis and FLAC. What macOS can not open is decoded by a built-in copy of FFmpeg
- **Documents:** PDF
- **Colour:** pictures and videos keep their Display P3 colours on a display that can show them
- **Native look:** macOS toolbar, glass window background, thumbnail strip that can auto-hide (toolbar button or T; always auto-hides in full screen)
- **Slide:** the next picture or video pushes the last one out, in the direction you go
- **Full screen:** double-click a picture to see only the picture; controls come back when the pointer moves
- **Multiple windows:** Cmd+N puts a second window beside this one, to compare two pictures
- **Zoom:** small pictures (up to 6 megapixels) keep sharp pixel edges when enlarged; transparent ones lie on a checkerboard
- **Video:** repeat, speed from 0.25x to 2x, step by one frame, volume
- **Trackpad:** pinch to zoom, swipe to change file, two fingers to pan or to turn the pages of a PDF. Zooming keeps what is under the pointer in place
- **Thumbnail strip:** scroll over it, or drag the bar below it, to look for a file far away; the picture stays until you click a thumbnail
- **Info panel:** dimensions, color, camera and lens data, GPS, video codecs, PDF properties
- **File actions:** rotate, copy, move to Trash with undo, reveal in Finder, print, export, set as desktop picture, edit in Preview, Open With, Open Recent
- **Usage menu:** memory and disk use of the app and the Mac
- **Considerate:** the display stays on during a slideshow or video, and Reduce Motion is followed
- **Open at Login:** optional, starts hidden so the first file opens quickly

| Info panel | Video |
| --- | --- |
| ![Info panel](docs/screenshots/info.png) | ![Video](docs/screenshots/video.png) |

![Full screen](docs/screenshots/fullscreen.png)

## Install

Requires macOS 15 or later, on an **Apple silicon or Intel** Mac. It has been tested on macOS 27 with Apple silicon only; the Intel half was tested there through Rosetta.

1. Download the zip for your Mac from [Releases](../../releases/latest):
   - `Media-Viewer-0.7.0-macos-apple-silicon.zip` for M1 and later
   - `Media-Viewer-0.7.0-macos-intel.zip` for Intel

   Apple menu → **About This Mac** tells which one you have.
2. Unzip it and move **Media Viewer** to `/Applications`.
3. The app is signed ad hoc and **not notarized**, so macOS blocks the first launch. Open **System Settings → Privacy & Security** and click **Open Anyway**, or remove the quarantine flag:

   ```sh
   xattr -dr com.apple.quarantine "/Applications/Media Viewer.app"
   ```

To make it the default viewer for a type: select a file in Finder, press **Cmd+I**, choose Media Viewer under **Open with**, then **Change All**.

## Shortcuts

| Keys | Action |
| --- | --- |
| Left / Right | Previous / next file |
| Space | Next file, or play / pause a video |
| Up / Down | PDF page, otherwise previous / next |
| F, Enter, double-click | Full screen picture |
| Esc | Back |
| Cmd + / Cmd - | Zoom in / out |
| Cmd 0 / Cmd 9 | Actual size / fit |
| Cmd L / Cmd R | Rotate (view only, the file is not changed) |
| G / D | Grid / include subfolders |
| 1 – 5, \` | Rate with stars (the same key again removes them) / no rating |
| Option 1 – 5, 6, 0 | Show only files with at least that many stars, unrated, all |
| Shift Cmd M / Shift Cmd C | Move / copy all shown files to a folder |
| I / S / T | Info / slideshow / auto-hide thumbnails |
| J K L, M | Video: back, play, forward, mute |
| [ ] / , . / R | Video: slower, faster / previous, next frame / repeat |
| Shift Up / Shift Down | Video: volume |
| Cmd N | New window, side by side |
| Cmd O / Cmd C / Shift Cmd R | Open / copy / reveal in Finder |
| Cmd Delete / Cmd Z | Move to Trash / undo the last move or deletion |
| Cmd P / Cmd E / Shift Cmd E | Print / edit in Preview / export |
| ? | Show all shortcuts |

Cmd+W closes a window; on the last one it hides the app, so the next file opens fast. Cmd+Q quits the window in front. Each window is a separate instance of the app, with its own Dock icon and memory use.

## Build from source

You need Xcode (or the Command Line Tools) and the Blood **0.0.30** toolchain. Blood is pre-alpha, so other versions may not compile this code.

```sh
curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version 0.0.30
git clone https://github.com/dicka88/blood-media-viewer.git
cd blood-media-viewer
./build-app.sh            # builds "build/Media Viewer.app" for this Mac
./build-app.sh --install  # also copies it to /Applications
./build-app.sh --release  # one app for Apple silicon and one for Intel, zipped
```

The first build also downloads FFmpeg and dav1d, checks them against fixed checksums and compiles them, which takes a few minutes and needs Python 3 and, for fast Intel decoders, `brew install nasm`. They are kept in `~/Library/Caches/blood-media-viewer`.

Run the checks with `blood check`, `blood test` and `blood lint`.

## How it is put together

| File | Role |
| --- | --- |
| `main.blood` | App loop and the bridge to the native code |
| `state.blood` | State, commands and tests |
| `library.blood` | Sorting, ratings, filters and the grid |
| `view.blood` | UI, built with Blood's `pkg/ui` |
| `gpu.blood` | Texture cache and prefetch |
| `media.m` | Decoding with ImageIO, Core Image on Metal, PDFKit and AVFoundation |
| `codecs/` | The library with FFmpeg and dav1d, loaded when a file needs it, and the scripts that build it |
| `library.m` | Listing and watching the folder, Finder tags, moving files and undo |
| `native.m` | Toolbar, menus, trackpad, file actions and window behaviour |

Video frames and photos reach Metal through shared pixel buffers, without a CPU copy. While a video plays with nothing drawn over it, a system layer shows it, so no frame is redrawn by the toolkit: `AVPlayerLayer` for what macOS plays, `AVSampleBufferDisplayLayer` for what FFmpeg decodes. FFmpeg uses the chip's video unit for H.264, HEVC, VP9, MPEG-2, MPEG-4 and ProRes, and for AV1 from M3 on. Meanwhile only the progress slider is drawn, once for each pixel it moves.

## Performance

Approximate figures from an M1 Pro, measured during development on builds before the 0.4.0 toolbar and glass:

- Cold start to first picture: about 0.6–0.7 s
- Opening a file while the app is running: about 0.35 s
- Clean release build: 25–28 s; after a one-line change: about 1.5 s
- App size: 8 MB for Apple silicon and 11 MB for Intel (4 and 5 MB zipped), of which 6 to 8 MB are the extra decoders. They are loaded only when a file needs them
- Video playback (app process, M1 Pro, 4K 30 fps clips): about 5–8% CPU and 135–215 MB for HEVC and VP9; about 30% CPU and 550 MB for AV1, which this chip has no video unit for

## Limitations

- macOS only
- A viewer, not an editor: no annotation, cropping or PDF text selection
- At most 100,000 files are listed; changes on some network volumes are not noticed
- HDR pictures are shown in standard range. Subtitles and a choice of sound track are missing
- RealMedia, Cinepak, Indeo, Sorenson Video, Bink, Flash Screen Video and similar old video codecs are left out to keep the app small
- Old or rare formats such as XCF, WBMP, MNG, EPS, Cineon and Sigma X3F do not open, nor do copy-protected videos
- Some window and input behaviour relies on workarounds for gaps in the pre-alpha UI toolkit, which a new Blood version may break

## Licences of included software

The app contains [FFmpeg](https://ffmpeg.org) (LGPL 2.1 or later) and [dav1d](https://code.videolan.org/videolan/dav1d) (BSD 2-Clause) in the separate, replaceable library `libcodecs.dylib`. See [codecs/LICENSES.txt](codecs/LICENSES.txt).
