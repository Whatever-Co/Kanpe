#!/bin/bash
# Build the working tree and install it to ~/Applications/Kanpe.app, here or on another Mac over ssh.
#
#   scripts/deploy-test.sh          this Mac
#   scripts/deploy-test.sh <host>   ssh host
#
# Signed with Developer ID like a release, not with the Debug certificate: macOS ties the Accessibility,
# microphone, audio-capture and Keychain approvals to the signature, so a Debug build would lose them.
# Not notarized, which is fine for a copy made by rsync (no quarantine flag).
set -euo pipefail

HOST=${1:-}
FEED=https://github.com/Whatever-Co/Kanpe/releases/latest/download/appcast.xml
TEAM=G5G54TCH8W
STAGING=Library/Caches/kanpe-deploy

cd "$(dirname "$0")/.."

# Same build number as the published release: lower and Sparkle would replace the test build with that
# release; higher and the next release might not be offered.
APPCAST=$(curl -fsSL "$FEED")
BUILD=$(sed -n 's:.*<sparkle\:version>\([0-9]*\)</.*:\1:p' <<<"$APPCAST" | head -1)
PUBLISHED=$(sed -n 's:.*<sparkle\:shortVersionString>\([^<]*\)</.*:\1:p' <<<"$APPCAST" | head -1)
[[ -n $BUILD && -n $PUBLISHED ]] || { echo "error: cannot read the published version from $FEED" >&2; exit 1; }
VERSION="$PUBLISHED-test.$(git rev-parse --short HEAD)"
[[ -z $(git status --porcelain --untracked-files=no) ]] || VERSION+=".dirty"

xcodegen generate
xcodebuild -quiet -project Kanpe.xcodeproj -scheme Kanpe -configuration Release -derivedDataPath build \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" build

APP=build/Build/Products/Release/Kanpe.app
codesign --verify --deep --strict \
  -R="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = $TEAM" \
  "$APP"

on_target() { if [[ -n $HOST ]]; then ssh "$HOST" "$@"; else (cd ~ && bash -c "$*"); fi; }

on_target "mkdir -p $STAGING"
DEST=$HOME/$STAGING
[[ -z $HOST ]] || DEST=$HOST:$STAGING
rsync -a --delete "$APP/" "$DEST/Kanpe.app/"
on_target "bash -s" <<'INSTALL'
set -euo pipefail
cd ~
staged=Library/Caches/kanpe-deploy
running() { pgrep -f "$HOME/Applications/Kanpe.app/Contents/MacOS/Kanpe" >/dev/null; }

# The check and the quit stay together: a recording can start between separate steps.
if [[ -d Documents/Kanpe ]]; then
  recording=$(find Documents/Kanpe -maxdepth 2 \( -name transcript.md -o -name '*.m4a' \) -mmin -1)
  if [[ -n $recording ]]; then
    rm -r "$staged"
    echo "error: a meeting is being recorded, or ended less than a minute ago" >&2; exit 1
  fi
fi
if running; then
  osascript -e 'tell application id "co.whatever.Kanpe" to quit'
  for _ in {1..20}; do running || break; sleep 0.5; done
  if running; then echo "error: Kanpe did not quit" >&2; exit 1; fi
fi
mkdir -p Applications
rsync -a --delete "$staged/Kanpe.app/" Applications/Kanpe.app/
rm -r "$staged"
codesign --verify --deep --strict Applications/Kanpe.app
open "$HOME/Applications/Kanpe.app"
INSTALL

echo "Installed $VERSION (build $BUILD) on ${HOST:-this Mac}"
