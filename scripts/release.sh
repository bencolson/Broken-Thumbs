#!/usr/bin/env bash
# Broken Thumbs release pipeline. Used by .github/workflows/release.yml and runnable locally on macOS.
#
#   VERSION=v1.0 ./scripts/release.sh build
#   VERSION=v1.0 ./scripts/release.sh notarize   # uses NOTARY_PROFILE or ASC_KEY_*
#   VERSION=v1.0 ./scripts/release.sh all
set -euo pipefail

cd "$(dirname "$0")/.."
OUT=build
ARCHIVE="$OUT/Broken Thumbs.xcarchive"
APP="$OUT/export/Broken Thumbs.app"
SECRETS="Config/Secrets.xcconfig"

read_xcconfig() {
  local key="$1"
  [ -f "$SECRETS" ] || return 0
  awk -F'=' -v k="$key" '
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
      sub("^[^=]*=[[:space:]]*", "")
      sub("[[:space:]]*$", "")
      gsub("/\\$\\(\\)/", "//")
      print
      exit
    }
  ' "$SECRETS"
}

detect_team_id() {
  security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*Developer ID Application:.*(\([A-Z0-9]\{10\}\)).*/\1/p' \
    | head -1
}

VERSION="${VERSION:-v1.0}"
MARKETING="${VERSION#v}"
BUILD_NUMBER="${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-$(date +%Y%m%d%H%M)}}"
DMG="$OUT/Broken-Thumbs-$MARKETING.dmg"

TEAM_ID="${TEAM_ID:-$(read_xcconfig DEVELOPMENT_TEAM)}"
[ -n "$TEAM_ID" ] || TEAM_ID="$(detect_team_id)"
NOTARY_PROFILE="${NOTARY_PROFILE:-$(read_xcconfig NOTARY_PROFILE)}"

build() {
  : "${TEAM_ID:?set TEAM_ID or install a Developer ID Application certificate in your keychain}"
  mkdir -p "$OUT"

  local args=(
    -project Broken-Thumbs.xcodeproj
    -scheme "Broken Thumbs"
    -configuration Release
    -archivePath "$ARCHIVE"
    -derivedDataPath "$OUT/dd"
    ARCHS="arm64 x86_64"
    ONLY_ACTIVE_ARCH=NO
    DEVELOPMENT_TEAM="$TEAM_ID"
    CODE_SIGN_STYLE=Manual
    CODE_SIGN_IDENTITY="Developer ID Application"
    ENABLE_HARDENED_RUNTIME=YES
    MARKETING_VERSION="$MARKETING"
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER"
    DEBUG_INFORMATION_FORMAT=dwarf-with-dsym
    OTHER_CODE_SIGN_FLAGS="--timestamp"
  )

  rm -rf "$ARCHIVE"
  xcodebuild "${args[@]}" archive

  cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
</dict></plist>
EOF

  rm -rf "$OUT/export"
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" -exportOptionsPlist "$OUT/ExportOptions.plist"
  codesign --verify --deep --strict --verbose=2 "$APP"
}

notary_submit() {
  local file="$1"
  if [ -n "$NOTARY_PROFILE" ]; then
    xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait
  else
    : "${ASC_KEY_ID:?set NOTARY_PROFILE or ASC_KEY_ID/ASC_ISSUER_ID/ASC_KEY_P8}" "${ASC_ISSUER_ID:?}" "${ASC_KEY_P8:?}"
    local key="$OUT/AuthKey.p8"
    printf '%s' "$ASC_KEY_P8" > "$key"
    trap 'rm -f "$key"' RETURN
    xcrun notarytool submit "$file" --key "$key" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
  fi
}

notarize() {
  if [ ! -d "$APP" ]; then
    echo "error: exported app not found at $APP — run './scripts/release.sh build' first" >&2
    exit 1
  fi
  : "${TEAM_ID:?set TEAM_ID or install a Developer ID Application certificate in your keychain}"

  # 1. Notarize and staple the app itself so it passes Gatekeeper offline once copied out of the DMG.
  rm -f "$OUT/notarize.zip" "$DMG"
  ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
  notary_submit "$OUT/notarize.zip"
  rm -f "$OUT/notarize.zip"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type exec --verbose=2 "$APP"

  # 2. Drag-to-install DMG: the app plus an Applications shortcut.
  local stage="$OUT/dmg-stage"
  rm -rf "$stage" && mkdir -p "$stage"
  ditto "$APP" "$stage/Broken Thumbs.app"
  ln -s /Applications "$stage/Applications"
  hdiutil create -volname "Broken Thumbs" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$DMG"
  rm -rf "$stage"

  # 3. Sign, notarize, and staple the DMG.
  codesign --force --timestamp --sign "Developer ID Application" "$DMG"
  notary_submit "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
  echo "Notarized disk image: $DMG"
}

case "${1:?usage: release.sh build|notarize|all}" in
  build)    build ;;
  notarize) notarize ;;
  all)      build && notarize ;;
  *)        echo "usage: release.sh build|notarize|all" >&2; exit 1 ;;
esac
