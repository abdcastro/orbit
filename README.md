<p align="center"><img src="images/icon.png" width="128" alt="Astraea Orbit icon"></p>
<h1 align="center">Astraea Orbit</h1>
<p align="center">Convert, compress, crop and merge files right where they are in Finder.<br>Free and open source, for macOS 26.</p>
<p align="center"><a href="../../releases/latest/download/Astraea-Orbit.dmg"><b>Download for Mac</b></a> · <a href="../../releases/latest">Release notes</a> · <a href="https://astraea.mx">astraea.mx</a></p>

![The Orbit ring around an image, with a bubble for each format](images/convert.jpg)

Middle-click (or two-finger tap) a file in Finder and a Liquid Glass ring opens around it with conversions for
that file type. Pick one, and the file is converted in place. The original goes to the Trash, and ⌘Z brings it back.

## Install

1. [Download Astraea-Orbit.dmg](../../releases/latest/download/Astraea-Orbit.dmg) and open it.
2. Drag **Orbit** into Applications and open it.
3. Allow **Accessibility** and **Finder** when Orbit asks.

Needs macOS 26 or later, on Apple silicon or Intel. The app is signed and notarized by Apple, and ffmpeg is included.

## What it does

| You click | Astraea Orbit offers |
|---|---|
| Image (jpg, png, heic, webp, avif, tiff, gif, bmp, raw…) | JPG · PNG · HEIC · WEBP · AVIF · TIFF · GIF · BMP · PDF |
| PDF | Inner ring: JPG · PNG · HEIC · WEBP · TIFF · GIF · BMP — outer ring: DOCX · DOC · RTF · TXT · ODT · HTML · MD |
| Audio | MP3 · WAV · M4A · AAC · FLAC · AIFF · OGG · OPUS · ALAC · WMA |
| Video | Inner ring: MP4 · MOV · M4V · MKV · WEBM · AVI · WMV · GIF — outer ring: every audio format |
| Zip file | Unzip · Rename · Share |
| Folder, app, or anything else | Compress · Rename · Share |

- Multi-page PDFs → images become a folder of pages (TIFF keeps all pages in one file).
- Documents → PDF keep their pictures and tables. Word files (DOCX/DOC) are read through Quick Look's
  Office renderer, since Apple's Word reader drops pictures. ODT still goes through Apple's reader.
- Scanned PDFs without text are OCR'd on-device when converting to documents.
- WebP is written by Astraea Orbit's built-in lossless encoder (macOS can read WebP but not write it).

| Compress to an exact size | Crop images and PDFs |
|---|---|
| ![Choosing a size for a video](images/compress.jpg) | ![Cropping a page of a PDF](images/crop.jpg) |

## Use

- **Middle-click** a file, or hover over it and **tap the trackpad with two fingers**
  (works whether or not “Secondary click” / “Tap to click” are enabled).
- Hover to preview, click to convert. Arrow keys / Tab move between options, Return picks, Esc closes.
  Clicking anywhere outside the bubbles closes the ring immediately and still reaches Finder, so you
  can start dragging the file straight away.
- **In corners and tight edges** one group of formats is split over two rings when that makes the menu
  clearly smaller than one long arc (so up to two rings for most files, three for PDFs).
- **Tool bubbles** sit just outside the ring (single files): compress at the bottom-right, crop at
  the bottom-left. Near a screen edge they move to the open side; in a corner they sit side by
  side along the curve of the ring.
- **Crop (images, PDFs):** drag the corners/edges, Crop. PDFs show a page strip: crop each page on its
  own, "Same crop on every page", "Keep only this page", or delete pages (hover a thumbnail, or ⌫).
- **Crop audio:** trim with the side handles, click anywhere to split, hover a clip for its delete
  button (deleted clips can be restored). Scroll or pinch to zoom; the strip below shows where you are.
  Space plays (deleted parts are skipped). ⌘Z undoes edits in any tool window.
- **Videos** get the same audio-crop bubble: the audio editor with the video above it. Trim, split and
  delete clips on the waveform (the picture is cut with it), and drag the picture's edges to crop the
  whole video. One Save applies both.
- **Merge into PDF:** with several images / PDFs / text documents selected, the merge bubble opens a
  window to drag them into order (or sort by name / reverse), name the result, and Merge. Pictures get
  a page each (Letter-sized, turned to fit), PDFs keep their pages, documents are laid out with their pictures and tables.
  The originals are untouched; the new PDF is saved next to the first file.
- **Compress to size:** the bubble at the ring's bottom-right (single files). Pick a size with the
  slider or type an exact number of MB, then Compress. The file keeps its format and is replaced
  in place (original to the Trash, undoable). Images trade quality then resolution; PDFs first
  optimise their images, and at very small sizes pages become images; Word/Pages/OpenDocument files
  shrink their pictures; audio and video are re-encoded to fit.
- **Multiple files:** trigger on any file in a selection to act on all of them. Only formats every
  file can reach are offered (files already in that format are skipped); if they have nothing in
  common — e.g. a PDF and a WAV — or the selection includes folders or unsupported items, you get
  Compress (one Archive.zip) · Rename · Share for all of them.
- **Rename several items:** find-and-replace across every selected name, with a live preview. It's in
  the circle for mixed selections, and a bubble at the bottom-left when the circle shows conversions.
  Match case and include-extensions options; clashes ("Already exists", "Same as another") are
  flagged and block the rename. Swaps and case-only changes work; icon positions are kept.
- **Unzip:** a single zip gets Unzip in place of Compress. One item inside unpacks as that item;
  several unpack into a folder named after the zip. The zip is kept.
- **Undo:** the arrow bubble on a converted file, ⌘Z in Finder (within 10 min), or the menu bar.
  While a tool window is open, ⌘Z only takes back edits in that window (splits, deletes, trims, crops,
  merge order, typing) and never undoes file changes.
  A batch is undone as one step.
- Unsupported items (apps, disk images, .exe, niche formats) get Compress · Rename · Share.
- Right-click is never touched — Finder's normal context menu still works.
- Menu bar icon: pause Astraea Orbit, toggle each trigger, glass transparency (Clear … Frosted),
  appearance (Light / Dark), launch at login, quit.
- Out of the box: both triggers on, glass at 40% (toward Clear), Dark, and Launch at Login
  (turned on the first time it runs from /Applications).

## Permissions and privacy

- **Accessibility**: to see middle-clicks and find the item under the pointer.
  Two-finger taps are read from the trackpad's raw touches (Apple's private MultitouchSupport framework).
- **Automation → Finder**: to ask Finder which file was clicked.

Files are converted on your Mac. Orbit has no accounts, analytics or uploads. The one thing that may
reach the internet: converting a web page (HTML) that shows online pictures can make macOS load them. Orbit's log
stays in `~/Library/Logs/Astraea Orbit.log`.

## Build

You need macOS 26 and Apple's Command Line Tools (`xcode-select --install`). Xcode isn't needed.

```bash
zsh build.sh            # → build/Orbit.app
```

Audio and video need ffmpeg, which is too big for the repository. Without it the build uses Homebrew's ffmpeg
if you have one. To include the same one the download has, copy it from an installed Orbit and build again:

```bash
mkdir -p ffmpeg/bin && cp /Applications/Orbit.app/Contents/Helpers/ffmpeg ffmpeg/bin/ffmpeg
```

Your own build is ad-hoc signed but has the same bundle ID as the download (`mx.astraea.orbit`), so macOS
may ask for permissions again when you switch between them. If they stop working, remove Orbit from
System Settings → Privacy & Security → Accessibility and add it again.

The Swift module and the source folder are called `Halo`, the app's first name.

The logo (nine white beads on a ring in perspective) is drawn in code (`Sources/Halo/Logo.swift`), shared by
the app icon, the startup screen and the menu bar icon. To redraw the icon after changing it:

```bash
"build/Orbit.app/Contents/MacOS/Orbit" --make-icon /tmp/AppIcon.iconset
iconutil -c icns /tmp/AppIcon.iconset -o Resources/AppIcon.icns
```

The logo files in `Brand/` are written by `build/Orbit.app/Contents/MacOS/Orbit --export-logo Brand`.

## ffmpeg

The download includes ffmpeg 9.1, built from unmodified sources as LGPL (no GPL or nonfree parts), universal, with
Apple's H.264 encoder. The complete source is `Orbit-ffmpeg-source.zip`, next to the DMG in
[every release](../../releases/latest). To build it, unpack that file and run, in a path without spaces:

```bash
zsh build-ffmpeg.sh archives work      # → work/ffmpeg
```

`ffmpeg/make-acknowledgements.sh` rewrites the license page in the app's menu. `ffmpeg/test` runs Orbit's own
convert, compress, crop and cut code on a folder of media.

## Releasing

Orbit can't go on the Mac App Store: it needs Accessibility access, reads the trackpad through a private
framework, and writes next to files the user never picked in an Open panel. It ships as a Developer ID signed,
notarized DMG instead.

1. Join the Apple Developer Program and create a **Developer ID Application** certificate.
2. Save notarization credentials once:
   `xcrun notarytool store-credentials astraea --apple-id … --team-id … --password <app-specific password>`
3. Build, sign, notarize and staple:

```bash
SIGN_ID="Developer ID Application: … (TEAMID)" NOTARY_PROFILE=astraea VERSION=1.0 zsh release.sh
```

That gives `build/Astraea-Orbit.dmg` (its window is laid out by `dmg/make-dmg.sh`, which asks Finder to save it), a universal (Apple silicon + Intel) app with the hardened
runtime and the Apple Events entitlement. Without `SIGN_ID`, `release.sh` makes a test DMG
that only opens on this Mac.

Every release carries two files: `Astraea-Orbit.dmg` (always that name, so download links keep working) and
`Orbit-ffmpeg-source.zip` (made by `ffmpeg/make-source-zip.sh`, required by the LGPL).

## License

Copyright (C) 2026 Astraea

Orbit is free software: you can redistribute it and/or modify it under the terms of the
[GNU General Public License version 3](LICENSE) as published by the Free Software Foundation. It comes with
no warranty. If you distribute a modified Orbit, you must share its source under the same license.

The ffmpeg inside the download is a separate program under the LGPL 2.1 or later; its licenses and those of its libraries are in
[ffmpeg/Acknowledgements.txt](ffmpeg/Acknowledgements.txt).
