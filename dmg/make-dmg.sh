#!/bin/zsh
# Packs Orbit.app into the download: a disk image whose window shows Orbit, an arrow and Applications.
#   zsh dmg/make-dmg.sh <Orbit.app> <output.dmg>
# Finder saves the window's layout, so this runs in a logged-in session and may ask to control Finder.
# The app is copied as it is: its signature and notarization ticket are untouched.
set -euo pipefail
HERE=${0:A:h}; ROOT=${HERE:h}; APP=${1:A}; OUT=${2:A}
VOL="Astraea Orbit"
T=$(mktemp -d); MNT=
cleanup() { [[ -n $MNT ]] && hdiutil detach -quiet -force "$MNT" 2>/dev/null; rm -rf "${T:?}" }
trap cleanup EXIT

# The background picture (see main.swift).
FLAGS=(); OV=$ROOT/.build/vfs/overlay.yaml
[[ -f $OV ]] && FLAGS=(-vfsoverlay $OV -Xcc -ivfsoverlay -Xcc $OV)
swiftc -O -swift-version 5 "${FLAGS[@]}" "$HERE/main.swift" "$ROOT/Sources/Halo/Logo.swift" -o "$T/background" 2>/dev/null

mkdir -p "$T/src/.background"
ditto "$APP" "$T/src/Orbit.app"
ln -s /Applications "$T/src/Applications"
"$T/background" "$T/src/.background/background.tiff"

MB=$(( $(du -sm "$T/src" | cut -f1) + 20 ))
hdiutil create -quiet -volname "$VOL" -srcfolder "$T/src" -fs HFS+ -format UDRW -size ${MB}m "$T/rw.dmg"
# Where it will be mounted for everyone. If another "Astraea Orbit" disk is open, a temporary folder works
# too, but its name ends up in the layout file.
MNT="/Volumes/$VOL"
[[ -e $MNT ]] && { MNT="$T/mnt"; mkdir "$MNT"; echo "Another \"$VOL\" disk is open; laying out in $MNT" }
hdiutil attach -quiet -readwrite -noverify -noautoopen -mountpoint "$MNT" "$T/rw.dmg"
SetFile -a E "$MNT/Orbit.app"       # "Orbit", not "Orbit.app"

# Window: 640 × 400 points of content, no toolbar; icons where main.swift drew their glow.
osascript <<OSA
tell application "Finder"
    tell folder (POSIX file "$MNT" as alias)
        open
        set w to container window
        set current view of w to icon view
        set toolbar visible of w to false
        set statusbar visible of w to false
        set bounds of w to {200, 140, 840, 568}
        set o to icon view options of w
        set arrangement of o to not arranged
        set icon size of o to 112
        set text size of o to 13
        set label position of o to bottom
        set shows item info of o to false
        set shows icon preview of o to false
        set background picture of o to file ".background:background.tiff"
        set position of item "Orbit.app" of w to {160, 190}
        set position of item "Applications" of w to {480, 190}
        update without registering applications
        close
        open
        delay 1
        close
    end tell
end tell
OSA
for i in {1..20}; do [[ -f "$MNT/.DS_Store" ]] && break; sleep 0.5; done
[[ -f "$MNT/.DS_Store" ]] || { echo "Finder didn't save the window layout."; exit 1 }
rm -rf "$MNT/.fseventsd" "$MNT/.Trashes"
# The disk's own icon. Added after Finder is done, because Finder removes it while saving the layout.
cp "$ROOT/Resources/AppIcon.icns" "$MNT/.VolumeIcon.icns"
SetFile -a C "$MNT"
codesign --verify --deep "$MNT/Orbit.app"   # --strict objects to the hidden-extension flag Finder keeps on the app
hdiutil detach -quiet "$MNT"; MNT=

rm -f "$OUT"
hdiutil convert -quiet "$T/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$OUT"
echo "Made $OUT"
