#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="/Applications/Meeting Companion.app"
if pgrep -x MeetingCompanion >/dev/null; then
  echo "Quit Meeting Companion before installing." >&2
  exit 1
fi
IDENTITY="${CODESIGN_IDENTITY:-$(cat "$ROOT_DIR/.codesign/identity" 2>/dev/null || printf '%s' '-')}"
if [[ "$IDENTITY" == - ]]; then
  if [[ -d "$APP_PATH" ]] &&
     [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Contents/Info.plist")" == local.meeting-companion ]] &&
     codesign -dv "$APP_PATH" 2>&1 | grep -q '^Authority='; then
      echo 'Set CODESIGN_IDENTITY to the existing certificate to preserve macOS permissions.' >&2
      exit 1
  fi
fi
INFO_PLIST="$ROOT_DIR/Resources/Info.plist"
if [[ "${ALLOW_SAME_BUILD:-0}" != 1 ]] && [[ -f "$APP_PATH/Contents/Info.plist" ]]; then
  SOURCE_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST")"
  INSTALLED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PATH/Contents/Info.plist")"
  if [[ ! "$SOURCE_BUILD" =~ ^[0-9]+$ ]] || [[ ! "$INSTALLED_BUILD" =~ ^[0-9]+$ ]]; then
    echo "CFBundleVersion must be numeric (source=$SOURCE_BUILD, installed=$INSTALLED_BUILD)." >&2
    exit 1
  fi
  if (( 10#$SOURCE_BUILD <= 10#$INSTALLED_BUILD )); then
    NEXT_BUILD=$((10#$INSTALLED_BUILD + 1))
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEXT_BUILD" "$INFO_PLIST"
    plutil -lint "$INFO_PLIST" >/dev/null
    echo "Incremented CFBundleVersion in Resources/Info.plist: $SOURCE_BUILD -> $NEXT_BUILD"
  fi
fi
CODESIGN_IDENTITY="$IDENTITY" "$ROOT_DIR/scripts/build-app.sh"
STAGE="$(mktemp -d /Applications/.meeting-companion.XXXXXX)"
trap 'if [[ -d "$STAGE/previous.app" ]]; then echo "Previous app preserved in $STAGE/previous.app" >&2; else rm -rf "$STAGE"; fi' EXIT
ditto "$ROOT_DIR/dist/Meeting Companion.app" "$STAGE/Meeting Companion.app"
"$ROOT_DIR/scripts/check-bundle.sh" "$STAGE/Meeting Companion.app"
if [[ -d "$APP_PATH" ]]; then
  mv "$APP_PATH" "$STAGE/previous.app"
fi
if ! mv "$STAGE/Meeting Companion.app" "$APP_PATH"; then
  if [[ -d "$STAGE/previous.app" ]]; then mv "$STAGE/previous.app" "$APP_PATH"; fi
  exit 1
fi
rm -rf "$STAGE/previous.app"
echo "Installed $APP_PATH"
