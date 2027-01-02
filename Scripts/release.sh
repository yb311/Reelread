#!/bin/bash
# Builds, signs, notarizes and packs Reelread, with the feed that copies in use look at for updates.
# GitHub runs this after every push to main (.github/workflows/release.yml). By hand:
#   VERSION=0.1.7 BUILD=7 Scripts/release.sh
# From the environment:
#   UPDATE_KEY        signs the update (needed)
#   SIGNING_IDENTITY  SHA-1 or name of a Developer ID certificate; "-" for a trial that only runs on this Mac
#   NOTARY_APPLE_ID, NOTARY_PASSWORD, SIGNING_TEAM   for Apple's check; needed unless the identity is "-"
#   FEED              another address for the feed, for trials
#   BUNDLE_ID, CONFIGURATION   for trials
# The results are in build/ship/out: Reelread.dmg and appcast.xml.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${VERSION:?}" "${BUILD:?}" "${UPDATE_KEY:?}"
IDENTITY=${SIGNING_IDENTITY:--}
CONFIGURATION=${CONFIGURATION:-Release}
SHIP=${SHIP:-$PWD/build/ship} OUT=${OUT:-$PWD/build/ship/out}
DOWNLOADS=https://github.com/yb311/Reelread/releases/download
rm -rf "$OUT"; mkdir -p "$OUT" "$SHIP"

echo "Building $VERSION ($BUILD)"
xcodebuild -project OmniVideo.xcodeproj -scheme OmniVideo -configuration "$CONFIGURATION" -destination 'generic/platform=macOS' \
  -derivedDataPath "$SHIP" MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" ${BUNDLE_ID:+PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID"} \
  build > "$SHIP/build.log" 2>&1 || { grep -E "error:" "$SHIP/build.log" | sort -u; tail -5 "$SHIP/build.log"; exit 1; }

APP=$OUT/Reelread.app
ditto "$SHIP/Build/Products/$CONFIGURATION/Reelread.app" "$APP"
PUBLIC=$(swift -suppress-warnings Scripts/release-keys.swift public <<< "$UPDATE_KEY")
plutil -replace SUPublicEDKey -string "$PUBLIC" "$APP/Contents/Info.plist"
[ -z "${FEED:-}" ] || plutil -replace SUFeedURL -string "$FEED" "$APP/Contents/Info.plist"

echo "Signing"
# From the inside out. Code that is only signed for this Mac may not load a framework under the hardened runtime.
if [ "$IDENTITY" = - ]; then OPTIONS=(); else OPTIONS=(--options runtime --timestamp); fi
sign() { codesign --force --sign "$IDENTITY" ${OPTIONS[@]+"${OPTIONS[@]}"} "$@"; }
SPARKLE=$APP/Contents/Frameworks/Sparkle.framework
sign "$SPARKLE/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
for tool in ffmpeg llama-server; do sign "$APP/Contents/MacOS/$tool"; done
sign --entitlements Config/Reelread.entitlements "$APP"
codesign --verify --deep --strict "$APP"

DISK=$OUT/Reelread.dmg
# A disk image with the app next to the Applications folder, to drag it there. Copies in use update from it too.
pack() {
  local stage=$SHIP/disk
  rm -rf "$stage" "$DISK"; mkdir -p "$stage"
  ditto "$APP" "$stage/Reelread.app"; ln -s /Applications "$stage/Applications"
  python3 Scripts/disk-window.py "$stage/.DS_Store"
  # Now and then the system still holds on to the image; that passes.
  for try in 1 2 3 4 5; do
    hdiutil create -quiet -ov -volname Reelread -srcfolder "$stage" -fs HFS+ -format ULFO "$DISK" && break
    [ $try -lt 5 ] || { echo "The disk image cannot be made."; exit 1; }
    sleep 5
  done
  rm -rf "$stage"
  [ "$IDENTITY" = - ] || codesign --force --sign "$IDENTITY" --timestamp "$DISK"
}
# Apple's check of a file, whose ticket is then fixed to $2, so that it also opens without a connection.
notarize() {
  notary() { xcrun notarytool "$@" --apple-id "${NOTARY_APPLE_ID:?}" --password "${NOTARY_PASSWORD:?}" --team-id "${SIGNING_TEAM:?}"; }
  notary submit "$1" --wait --timeout 30m --output-format json > "$SHIP/notary.json" || { cat "$SHIP/notary.json"; exit 1; }
  if [ "$(plutil -extract status raw -o - "$SHIP/notary.json")" != Accepted ]; then
    notary log "$(plutil -extract id raw -o - "$SHIP/notary.json")"
    exit 1
  fi
  xcrun stapler staple -q "$2"
}
if [ "$IDENTITY" != - ]; then
  echo "Waiting for Apple's check"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$SHIP/app.zip"
  notarize "$SHIP/app.zip" "$APP"
  spctl --assess --type execute "$APP"
fi
echo "Packing"
pack
if [ "$IDENTITY" != - ]; then
  notarize "$DISK" "$DISK"
  spctl --assess --type open --context context:primary-signature "$DISK"
fi

echo "Writing the feed"
SIGN_UPDATE=$SHIP/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update
SIGNATURE=$("$SIGN_UPDATE" --ed-key-file - -p "$DISK" <<< "$UPDATE_KEY")
"$SIGN_UPDATE" --verify --ed-key-file - "$DISK" "$SIGNATURE" <<< "$UPDATE_KEY"
MINIMUM=$(plutil -extract LSMinimumSystemVersion raw -o - "$APP/Contents/Info.plist")
cat > "$OUT/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Reelread</title>
    <item>
      <title>$VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MINIMUM</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <enclosure url="${ARCHIVE:-$DOWNLOADS/v$VERSION/Reelread.dmg}" length="$(stat -f %z "$DISK")" type="application/octet-stream" sparkle:edSignature="$SIGNATURE"/>
    </item>
  </channel>
</rss>
XML
plutil -convert xml1 -o /dev/null "$APP/Contents/Info.plist"
xmllint --noout "$OUT/appcast.xml"
echo "Ready: $DISK"
