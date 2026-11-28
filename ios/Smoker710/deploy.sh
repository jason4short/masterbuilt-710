#!/bin/bash
#
# deploy.sh — build Smoker710, install it on the connected iPhone, and launch.
# xcodebuild (device build + signing) → devicectl (install/launch). Signs with your
# Apple Developer team: put its ID in ios/Smoker710/.team (untracked) or pass TEAM=.
#
# Usage:  ./deploy.sh              build + install + launch (console → ~/Desktop/smoker710.log)
#         ./deploy.sh --no-launch  skip launch (e.g. phone locked)
#         DEVICE=<udid> ./deploy.sh   pick a specific phone
#
set -euo pipefail
cd "$(dirname "$0")"

TEAM="${TEAM:-$(cat .team 2>/dev/null)}"
[ -n "$TEAM" ] || { echo "Set TEAM=<team id> or write it to ios/Smoker710/.team" >&2; exit 1; }
BUNDLE_ID="local.masterbuilt.Smoker710"
DD="build/DD"
LOG="build/deploy.log"
mkdir -p build

command -v xcodegen >/dev/null && xcodegen generate -q

echo "▸ Building for device (Debug, signed)…"
xcodebuild -project Smoker710.xcodeproj -scheme Smoker710 -configuration Debug \
    -destination 'generic/platform=iOS' -allowProvisioningUpdates \
    DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic \
    -derivedDataPath "$DD" build >"$LOG" 2>&1 \
  || { echo "✘ Build failed — tail of $LOG:"; grep -E 'error' "$LOG" | tail -20; exit 1; }
echo "  ✓ Build succeeded"

APP="$DD/Build/Products/Debug-iphoneos/Smoker710.app"
[ -d "$APP" ] || { echo "✘ App not found at $APP"; exit 1; }

# Match by name so another paired phone can't win a "first iPhone" match.
DEVICE_NAME="${DEVICE_NAME:-jason}"
DEVICE="${DEVICE:-$(xcrun devicectl list devices 2>/dev/null \
  | grep -i iphone | grep -i physical | grep -iE 'connected|available \(paired\)' | grep -vi unavailable \
  | grep -i "$DEVICE_NAME" \
  | grep -oE '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}' \
  | head -1 || true)}"
[ -n "$DEVICE" ] || { echo "✘ No reachable iPhone matching '$DEVICE_NAME' (plug in / unlock / trust)"; exit 1; }

echo "▸ Installing to ${DEVICE}…"
xcrun devicectl device install app --device "$DEVICE" "$APP" >/dev/null
echo "  ✓ Installed"

if [ "${1:-}" != "--no-launch" ]; then
  LOGFILE="$HOME/Desktop/smoker710.log"
  echo "▸ Launching (console → $LOGFILE)…"
  : > "$LOGFILE"
  nohup xcrun devicectl device process launch --device "$DEVICE" \
      --terminate-existing --console "$BUNDLE_ID" 2>&1 | tr -d '\r' >> "$LOGFILE" &
  disown
  sleep 3
  if [ -s "$LOGFILE" ]; then echo "  ✓ Launched"; else echo "  ⚠︎ Launch may have failed (phone locked?)"; fi
fi
echo "✔ Done"
