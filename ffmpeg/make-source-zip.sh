#!/bin/zsh
# Packs the sources and build scripts for the LGPL: ./make-source-zip.sh <archives folder>  →  bin/Orbit-ffmpeg-source.zip
set -euo pipefail
HERE=${0:A:h}; DL=${1:A}; T=$(mktemp -d); D="$T/Orbit-ffmpeg-source"; mkdir -p "$D/archives" "$HERE/bin"
awk '{print $2}' "$HERE/sources.txt" | while read -r f; do cp "$DL/$f" "$D/archives/"; done
cp "$HERE"/{build-ffmpeg.sh,pkg-config,sources.txt,Acknowledgements.txt} "$D/"
print "The unmodified sources of the ffmpeg inside Orbit.app and everything in it. To build it on a Mac:\n\n  ./build-ffmpeg.sh archives work\n\nThen replace Orbit.app/Contents/Helpers/ffmpeg with work/ffmpeg; Acknowledgements.txt says how to sign it again." > "$D/README.txt"
rm -f "$HERE/bin/Orbit-ffmpeg-source.zip"; (cd "$T" && zip -qr0 "$HERE/bin/Orbit-ffmpeg-source.zip" Orbit-ffmpeg-source); rm -rf "${T:?}"
ls -la "$HERE/bin/Orbit-ffmpeg-source.zip"
