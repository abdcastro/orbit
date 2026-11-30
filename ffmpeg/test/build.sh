#!/bin/zsh
# Builds the test into a small .app around a copy of the bundled ffmpeg: ./build.sh <output folder> [arm64|x86_64]
set -euo pipefail
OUT=${1:A}; ARCH=${2:-arm64}; cd "${0:A:h}/../.."
OV=$PWD/.build/vfs/overlay.yaml; FLAGS=(); [[ -f $OV ]] && FLAGS=(-vfsoverlay $OV -Xcc -ivfsoverlay -Xcc $OV)
A="$OUT/MediaTest-$ARCH.app/Contents"; mkdir -p "$A/MacOS" "$A/Helpers"; cp ffmpeg/bin/ffmpeg "$A/Helpers/"
SRC=(Sources/Halo/**/*.swift); SRC=(${SRC:#*/main.swift})
swiftc -O -swift-version 5 -target "$ARCH-apple-macosx26.0" -module-name Halo "${FLAGS[@]}" $SRC ffmpeg/test/main.swift -o "$A/MacOS/MediaTest"
