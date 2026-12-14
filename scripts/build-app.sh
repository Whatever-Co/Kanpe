#!/bin/bash
# Build Kanpe.app signed with Developer ID, as released: <out>/export/Kanpe.app
#
#   scripts/build-app.sh <version> <build number> <out dir under build/, wiped first>
#
# archive + export, not a plain build: export re-signs Sparkle's nested helpers, and a plain build adds
# the get-task-allow entitlement, which lets other processes attach to the app.
set -euo pipefail

VERSION=${1:?version}
BUILD=${2:?build number}
OUT=${3:?output directory}
[[ $OUT == build/?* && $OUT != *..* ]] || { echo "error: the output directory must be under build/" >&2; exit 1; }

cd "$(dirname "$0")/.."

rm -rf "$OUT"
mkdir -p "$OUT"

xcodegen generate
xcodebuild -project Kanpe.xcodeproj -scheme Kanpe -configuration Release \
  -derivedDataPath build -archivePath "$OUT/Kanpe.xcarchive" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
  archive

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>teamID</key><string>G5G54TCH8W</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -archivePath "$OUT/Kanpe.xcarchive" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" -exportPath "$OUT/export"

codesign --verify --deep --strict "$OUT/export/Kanpe.app"
