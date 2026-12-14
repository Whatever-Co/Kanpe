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
STAGING=Library/Caches/kanpe-deploy

cd "$(dirname "$0")/.."

# Same build number as the published release: lower and Sparkle would replace the test build with that
# release; higher and the next release might not be offered.
APPCAST=$(curl -fsSL "$FEED")
BUILD=$(sed -n 's:.*<sparkle\:version>\([0-9]*\)</.*:\1:p' <<<"$APPCAST" | head -1)
PUBLISHED=$(sed -n 's:.*<sparkle\:shortVersionString>\([^<]*\)</.*:\1:p' <<<"$APPCAST" | head -1)
[[ -n $BUILD && -n $PUBLISHED ]] || { echo "error: cannot read the published version from $FEED" >&2; exit 1; }
VERSION="$PUBLISHED-test.$(git rev-parse --short HEAD)"
CHANGES=$(git status --porcelain -- Sources Resources Config project.yml)
[[ -z $CHANGES ]] || VERSION+=".dirty"

scripts/build-app.sh "$VERSION" "$BUILD" build/deploy-test
APP=build/deploy-test/export/Kanpe.app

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

codesign --verify --deep --strict "$staged/Kanpe.app"

# The check and the quit stay together: a recording can start between separate steps.
ls Documents >/dev/null  # stop here if unreadable: that must not pass as "not recording"
if [[ -d Documents/Kanpe ]]; then
  recording=$(find Documents/Kanpe/ -maxdepth 2 \( -name transcript.md -o -name '*.m4a' \) -mmin -1)
  if [[ -n $recording ]]; then
    echo "error: a meeting is being recorded, or ended less than a minute ago" >&2; exit 1
  fi
fi
if running; then
  osascript -e 'tell application id "co.whatever.Kanpe" to quit'
  for _ in {1..20}; do running || break; sleep 0.5; done
  if running; then echo "error: Kanpe did not quit" >&2; exit 1; fi
fi
# Kanpe is closed from here on: however this ends, reopen what is installed.
trap 'open "$HOME/Applications/Kanpe.app"' EXIT

# Replace the bundle as a whole, so a failure leaves the old one and no old file attributes stay.
mkdir -p Applications
old=$staged/old.app
if [[ -e Applications/Kanpe.app ]]; then
  rm -rf "$old"
  mv Applications/Kanpe.app "$old"
fi
if ! mv "$staged/Kanpe.app" Applications/Kanpe.app; then
  rm -rf Applications/Kanpe.app
  [[ ! -e $old ]] || mv "$old" Applications/Kanpe.app
  echo "error: could not install the new Kanpe.app; any old one is back" >&2; exit 1
fi
rm -r "$staged" || echo "warning: could not remove $staged" >&2
INSTALL

echo "Installed $VERSION (build $BUILD) on ${HOST:-this Mac}"
