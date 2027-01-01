# Media Viewer

A small, fast photo, video and PDF viewer for macOS, written in [Blood](https://blood-lang.org) and drawn with Metal. It is meant as a lightweight alternative to Preview for looking through a folder.

![Main window](docs/screenshots/main.png)

## Features

- **Folder browsing:** open a file or a folder (or drag it onto the window) and step through everything in it, with or without its subfolders. New, changed and deleted files show up by themselves, and each folder opens at the file you saw last
- **Grid:** all files as thumbnails (G); click one to open it
- **Sort and rate:** sort by name, date or size; give 1 to 5 stars, show only the files with enough stars, then move or copy all of those to a folder. Stars are saved as Finder tags (`★★★`), and a move can be undone
- **Formats:** JPEG, PNG, HEIC/HEIF, AVIF, JPEG XL, GIF and WebP (animated too), TIFF, BMP, JPEG 2000, PSD, ICO, TGA, EXR, camera RAW (DNG, CR2, CR3, NEF, ARW, RAF, ORF, RW2), PDF, MP4, MOV, M4V
- **Native look:** macOS toolbar, glass window background, thumbnail strip that can auto-hide (toolbar button or T; always auto-hides in full screen)
- **Full screen:** double-click a picture to see only the picture; controls come back when the pointer moves
- **Multiple windows:** Cmd+N puts a second window beside this one, to compare two pictures
- **Zoom:** small pictures (up to 6 megapixels) keep sharp pixel edges when enlarged; transparent ones lie on a checkerboard
- **Video:** repeat, speed from 0.25x to 2x, step by one frame, volume
- **Trackpad:** pinch to zoom, swipe to change file, two fingers to pan
- **Info panel:** dimensions, color, camera and lens data, GPS, video codecs, PDF properties
- **File actions:** rotate, copy, move to Trash with undo, reveal in Finder, print, export, set as desktop picture, edit in Preview
- **Usage menu:** memory and disk use of the app and the Mac
- **Open at Login:** optional, starts hidden so the first file opens quickly

| Info panel | Video |
| --- | --- |
| ![Info panel](docs/screenshots/info.png) | ![Video](docs/screenshots/video.png) |

![Full screen](docs/screenshots/fullscreen.png)

## Install

Requires an **Apple silicon** Mac with macOS 15 or later. It has been tested on macOS 27 only.

1. Download `Media-Viewer-0.5.0-macos-arm64.zip` from [Releases](../../releases/latest).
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

You need Xcode (or the Command Line Tools) and the Blood **0.0.28** toolchain. Blood is pre-alpha, so other versions may not compile this code.

```sh
curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version 0.0.28
git clone https://github.com/dicka88/blood-media-viewer.git
cd blood-media-viewer
./build-app.sh            # builds "build/Media Viewer.app"
./build-app.sh --install  # also copies it to /Applications
```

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
| `library.m` | Listing and watching the folder, Finder tags, moving files and undo |
| `native.m` | Toolbar, menus, trackpad, file actions and window behaviour |

Video frames and photos reach Metal through shared pixel buffers, without a CPU copy. While a video plays with nothing drawn over it, a system `AVPlayerLayer` shows it, so no frame is redrawn by the toolkit.

## Performance

Approximate figures from an M1 Pro, measured during development on builds before the 0.4.0 toolbar and glass:

- Cold start to first picture: about 0.6–0.7 s
- Opening a file while the app is running: about 0.35 s
- Clean release build: 25–28 s; after a one-line change: about 1.5 s
- App size: about 2.3 MB
- Video playback (0.4.1, app process): about 9% CPU and 80–135 MB, down from about 25% and 190–245 MB in 0.4.0, on 1080p and 4K test clips

## Limitations

- macOS on Apple silicon only
- A viewer, not an editor: no annotation, cropping or PDF text selection
- At most 100,000 files are listed; changes on some network volumes are not noticed
- SVG files are offered by "Open With" but are not supported
- Some window and input behaviour relies on workarounds for gaps in the pre-alpha UI toolkit, which a new Blood version may break
