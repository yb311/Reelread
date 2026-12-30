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
# The results are in build/ship/out: Reelread.zip and appcast.xml.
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

ZIP=$OUT/Reelread.zip
pack() { rm -f "$ZIP"; ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"; }
pack
if [ "$IDENTITY" != - ]; then
  echo "Waiting for Apple's check"
  notary() { xcrun notarytool "$@" --apple-id "${NOTARY_APPLE_ID:?}" --password "${NOTARY_PASSWORD:?}" --team-id "${SIGNING_TEAM:?}"; }
  notary submit "$ZIP" --wait --timeout 30m --output-format json > "$OUT/notary.json" || { cat "$OUT/notary.json"; exit 1; }
  if [ "$(plutil -extract status raw -o - "$OUT/notary.json")" != Accepted ]; then
    notary log "$(plutil -extract id raw -o - "$OUT/notary.json")"
    exit 1
  fi
  xcrun stapler staple -q "$APP"
  spctl --assess --type execute "$APP"
  pack
fi

echo "Writing the feed"
SIGN_UPDATE=$SHIP/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update
SIGNATURE=$("$SIGN_UPDATE" --ed-key-file - -p "$ZIP" <<< "$UPDATE_KEY")
"$SIGN_UPDATE" --verify --ed-key-file - "$ZIP" "$SIGNATURE" <<< "$UPDATE_KEY"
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
      <enclosure url="${ARCHIVE:-$DOWNLOADS/v$VERSION/Reelread.zip}" length="$(stat -f %z "$ZIP")" type="application/octet-stream" sparkle:edSignature="$SIGNATURE"/>
    </item>
  </channel>
</rss>
XML
plutil -convert xml1 -o /dev/null "$APP/Contents/Info.plist"
xmllint --noout "$OUT/appcast.xml"
echo "Ready: $ZIP"
