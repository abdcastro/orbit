#!/bin/zsh
# Builds "Orbit.app" (Astraea Orbit) into ./build.
#   ./build.sh                      ad-hoc signed, for this Mac
#   SIGN_ID="Developer ID Application: …" ./build.sh
#                                   signed for distribution (hardened runtime, timestamp)
set -euo pipefail
cd "$(dirname "$0")"

FLAGS=()
# Work around Command Line Tools 26 shipping two module maps that both define SwiftBridging.
CLT=/Library/Developer/CommandLineTools/usr/include/swift
if [[ -f $CLT/bridging.modulemap && -f $CLT/module.modulemap ]] && grep -q SwiftBridging $CLT/module.modulemap; then
    mkdir -p .build/vfs
    : > .build/vfs/empty.modulemap
    cat > .build/vfs/overlay.yaml <<JSON
{ "version": 0, "case-sensitive": "false", "roots": [ { "type": "file", "name": "$CLT/bridging.modulemap", "external-contents": "$PWD/.build/vfs/empty.modulemap" } ] }
JSON
    OV=$PWD/.build/vfs/overlay.yaml
    FLAGS=(-vfsoverlay $OV -Xcc -ivfsoverlay -Xcc $OV)
fi

BUNDLE_ID=mx.astraea.orbit
# Too big for the repository: see "ffmpeg" in README.md. A signed build never goes out without it.
FFMPEG=ffmpeg/bin/ffmpeg
if [[ ! -f $FFMPEG && -n ${SIGN_ID:-} ]]; then echo "Missing $FFMPEG (see README.md)"; exit 1; fi
ARCHS=(${=ARCHS:-$(uname -m)})   # ARCHS="arm64 x86_64" builds a universal app
mkdir -p .build
BINS=()
for arch in $ARCHS; do
    swiftc -O -swift-version 5 -target "$arch-apple-macosx26.0" -module-name Halo \
        "${FLAGS[@]}" Sources/Halo/**/*.swift -o ".build/Orbit-$arch"
    BINS+=(".build/Orbit-$arch")
done

APP="build/Orbit.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create $BINS -output "$APP/Contents/MacOS/Orbit"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[[ -n ${VERSION:-} ]] && plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
[[ -n ${BUILD_NUMBER:-} ]] && plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
if [[ -f $FFMPEG ]]; then
    mkdir "$APP/Contents/Helpers"
    cp $FFMPEG "$APP/Contents/Helpers/ffmpeg"
else
    echo "No $FFMPEG: this build uses Homebrew's ffmpeg if there is one (see README.md)"
fi
cp ffmpeg/Acknowledgements.txt "$APP/Contents/Resources/Acknowledgements.txt"
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"

if [[ -n ${SIGN_ID:-} ]]; then
    codesign --force --options runtime --timestamp --identifier $BUNDLE_ID.ffmpeg --sign "$SIGN_ID" "$APP/Contents/Helpers/ffmpeg"
    codesign --force --options runtime --timestamp --entitlements Resources/Orbit.entitlements \
        --sign "$SIGN_ID" "$APP"
else
    [[ -f $FFMPEG ]] && codesign --force --sign - --identifier $BUNDLE_ID.ffmpeg "$APP/Contents/Helpers/ffmpeg"
    # Pin the designated requirement to the bundle ID so macOS keeps permissions across rebuilds.
    codesign --force --sign - --entitlements Resources/Orbit.entitlements --identifier $BUNDLE_ID \
        -r="designated => identifier \"$BUNDLE_ID\"" "$APP"
fi
echo "Built $PWD/$APP"
