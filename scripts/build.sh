#!/bin/zsh
# Builds the Fire tablet APK and the Matchbox Dashboard.app menu-bar app into ./build
#   ./scripts/build.sh            build both
#   ./scripts/build.sh --install  also copy Matchbox Dashboard.app to /Applications and launch it
#   UNIVERSAL=1 ./scripts/build.sh   Apple silicon + Intel binary (used for GitHub releases)
# (The Swift package, bundle ID, Android package and settings folder keep their original "Plinth" names.)
set -euo pipefail
ROOT="${0:A:h:h}"
OUT="$ROOT/build"
CACHE="$HOME/Library/Caches/Plinth"
mkdir -p "$OUT" "$CACHE"

echo "▸ Building Fire tablet app (APK)…"
# /Volumes/SSD is exFAT: macOS sprinkles ._ files that break Android resource merging, so build from a clean mirror.
rsync -a --delete --exclude '._*' --exclude '.gradle' --exclude 'build' "$ROOT/android/" "$CACHE/android/"
echo "sdk.dir=${ANDROID_HOME:-$HOME/Library/Android/sdk}" > "$CACHE/android/local.properties"
export JAVA_HOME="${JAVA_HOME_17:-/opt/homebrew/opt/openjdk@17}"
( cd "$CACHE/android" && ./gradlew --quiet --offline assembleDebug ) || ( cd "$CACHE/android" && ./gradlew --quiet assembleDebug )
rm -f "$OUT/Plinth.apk"
cp "$CACHE/android/app/build/outputs/apk/debug/app-debug.apk" "$OUT/MatchboxDashboard.apk"

echo "▸ Building Mac app (Xcode)…"
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "✗ xcodebuild not found — install Xcode from the App Store, then: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  exit 1
fi
if [[ "$(xcodebuild -version 2>/dev/null | head -1)" == "" ]]; then
  echo "✗ Xcode command-line tools are active but the full Xcode app is required to build the Mac app."
  echo "  Install Xcode, then: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  exit 1
fi

TABLET_VERSION=$(sed -n "s/.*versionName '\\(.*\\)'.*/\\1/p" "$ROOT/android/app/build.gradle")
NAME="Matchbox Dashboard"
PROJ="$ROOT/mac/Matchbox Dashboard.xcodeproj"
DERIVED="$CACHE/xcode"
ARCH_ARG=()
if [[ "${UNIVERSAL:-}" == 1 ]]; then
  ARCH_ARG=(ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO)
fi
xcodebuild -project "$PROJ" -scheme "Matchbox Dashboard" -configuration Release \
  -derivedDataPath "$DERIVED" \
  MARKETING_VERSION=1.3.0 CURRENT_PROJECT_VERSION=1 PLINTH_TABLET_VERSION="$TABLET_VERSION" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_ALLOWED=YES \
  "${ARCH_ARG[@]}" \
  > "$CACHE/xcode-build.log" 2>&1 \
  || { grep -E "error:" "$CACHE/xcode-build.log" | tail -25; echo "✗ Xcode build failed (full log: $CACHE/xcode-build.log)"; exit 1; }

BUILT="$DERIVED/Build/Products/Release/$NAME.app"
[[ -d "$BUILT" ]] || { echo "✗ Expected $BUILT"; exit 1; }

APP="$OUT/$NAME.app"
rm -rf "$APP" "$OUT/Plinth.app"
ditto --norsrc --noextattr "$BUILT" "$APP"
rsync -a --exclude '._*' "$ROOT/web/" "$APP/Contents/Resources/web/"
cp "$OUT/MatchboxDashboard.apk" "$APP/Contents/Resources/MatchboxDashboard.apk"

ICONSET="$CACHE/AppIcon.iconset"
rm -rf "$ICONSET"
swift "$ROOT/scripts/make-icon.swift" "$ICONSET" 2>/dev/null && iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

ENT="$ROOT/mac/Supporting Files/Plinth.entitlements"
/usr/libexec/PlistBuddy -c "Set :PlinthTabletVersion $TABLET_VERSION" "$APP/Contents/Info.plist" 2>/dev/null || true
find "$APP" -name '._*' -delete 2>/dev/null || true
xattr -cr "$APP"
codesign --force --deep --sign - --entitlements "$ENT" "$APP" >/dev/null
echo "✓ $APP"
echo "✓ $OUT/MatchboxDashboard.apk"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x "$NAME" 2>/dev/null || true
  # Retire the copy installed under the old name (moved to the Trash, not deleted).
  if [[ -d /Applications/Plinth.app ]]; then
    pkill -x Plinth 2>/dev/null || true; sleep 1
    mv /Applications/Plinth.app "$HOME/.Trash/Plinth $(date +%H%M%S).app"
  fi
  # ditto without resource forks: cp -R off the exFAT drive adds ._ files that break the code signature.
  rm -rf "/Applications/$NAME.app" && ditto --norsrc --noextattr "$APP" "/Applications/$NAME.app"
  find "/Applications/$NAME.app" -name '._*' -delete
  open "/Applications/$NAME.app" --args --open-manager
  echo "✓ Installed to /Applications and launched"
fi
