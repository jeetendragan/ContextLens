#!/bin/bash
# Builds Context Lens.app into ./build
#   ./build.sh            -> signed with "Context Lens Dev" if that identity exists, else ad-hoc signed (macOS may ask you to re-grant permissions after each rebuild)
#   SIGN_ID="My Cert" ./build.sh  -> signed with a stable identity, so permissions stick across rebuilds
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP="build.noindex/Context Lens.app"  # .noindex: Spotlight skips it, so only /Applications shows up
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ContextLens "$APP/Contents/MacOS/ContextLens"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Prefer the stable local identity when it exists, so permissions survive rebuilds.
if [ -z "${SIGN_ID:-}" ] && security find-identity -p codesigning 2>/dev/null | grep -q '"Context Lens Dev"'; then
  SIGN_ID="Context Lens Dev"
fi
codesign --force --deep --sign "${SIGN_ID:--}" "$APP"

# Install to /Applications so Spotlight, Finder and Login Items all find the one current copy.
DEST="/Applications/Context Lens.app"
if [ "${NO_INSTALL:-}" != "1" ]; then
  pkill -x ContextLens 2>/dev/null || true
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  echo ""
  echo "Installed: $DEST"
  echo "Run it with:  open \"$DEST\""
else
  echo ""
  echo "Built: $(pwd)/$APP"
  echo "Run it with:  open \"$APP\""
fi
