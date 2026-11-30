#!/bin/zsh
# Builds a downloadable DMG of Astraea Orbit.
#
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=astraea VERSION=1.0 ./release.sh
#
# SIGN_ID        a Developer ID Application certificate in your keychain (security find-identity -v -p codesigning)
# NOTARY_PROFILE a notarytool keychain profile, saved once with:
#                xcrun notarytool store-credentials astraea --apple-id <id> --team-id <TEAMID> --password <app-specific password>
# VERSION        optional; defaults to the version in Resources/Info.plist
#
# Without SIGN_ID it makes an unsigned test DMG that only opens on this Mac.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=${VERSION:-$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)}
BUILD_NUMBER=${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}
export VERSION BUILD_NUMBER
ARCHS="arm64 x86_64" zsh ./build.sh

APP="build/Orbit.app"
DMG="build/Astraea-Orbit.dmg"   # the same name every time, so the site's download link never changes
codesign --verify --strict --deep "$APP"

notarize() {   # file to submit; stops with Apple's log unless it's accepted
    local out id
    out=$(caffeinate -di xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json) || true
    id=$(print -r -- "$out" | plutil -extract id raw - 2>/dev/null) || id=
    if [[ $(print -r -- "$out" | plutil -extract status raw - 2>/dev/null) != Accepted ]]; then
        print -r -- "Not notarized: $out"
        [[ -n $id ]] && xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE"
        exit 1
    fi
    echo "Notarized $1 ($id)"
}

# The app gets its own ticket, so its first launch works offline once it's out of the DMG.
if [[ -n ${SIGN_ID:-} && -n ${NOTARY_PROFILE:-} ]]; then
    ZIP=build/Orbit-notarize.zip
    ditto -c -k --keepParent "$APP" "$ZIP"
    notarize "$ZIP"; rm -f "$ZIP"
    xcrun stapler staple "$APP"
fi

STAGE=$(mktemp -d)
ditto "$APP" "$STAGE/Orbit.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Astraea Orbit" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
rm -rf "${STAGE:?}"

if [[ -z ${SIGN_ID:-} ]]; then
    echo "Made $PWD/$DMG (unsigned test build: other Macs will refuse to open it)"
    exit 0
fi

codesign --sign "$SIGN_ID" --timestamp "$DMG"
if [[ -n ${NOTARY_PROFILE:-} ]]; then
    notarize "$DMG"
    xcrun stapler staple "$DMG"
    spctl --assess --type open --context context:primary-signature -v "$DMG"
    echo "Ready to publish: $PWD/$DMG"
else
    echo "Signed $PWD/$DMG, but not notarized (set NOTARY_PROFILE); Gatekeeper will warn on other Macs."
fi
