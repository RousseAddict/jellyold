#!/bin/bash
# Run on the Monterey build machine, from a synchronized repository.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${JELLYOLD_BUILD_MODE:-prod}
case "$MODE" in
  prod) IPA_NAME=jellyold_ios8.ipa ;;
  dev) IPA_NAME=jellyold_ios8_dev.ipa ;;
  *) echo "JELLYOLD_BUILD_MODE must be prod or dev" >&2; exit 1 ;;
esac
WORK=${JELLYOLD_BUILD_DIR:-"$HOME/Library/Caches/jellyold-build"}
DERIVED="$WORK/derived-ios8"
APP="$DERIVED/Build/Products/Debug-iphoneos/jellyold.app"
RUNTIME=/Library/Developer/Toolchains/swift-5.1.5-RELEASE.xctoolchain/usr/lib/swift/iphoneos
mkdir -p "$WORK"
cd "$ROOT/jellyold"
xcodebuild -project jellyold.xcodeproj -scheme jellyold -sdk iphoneos -configuration Debug \
  -derivedDataPath "$DERIVED" -toolchain org.swift.563202208261a \
  ARCHS=armv7 ONLY_ACTIVE_ARCH=NO IPHONEOS_DEPLOYMENT_TARGET=8.0 \
  OTHER_SWIFT_FLAGS='-D IOS8_TARGET' CODE_SIGN_IDENTITY='' CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  2>&1 | tee "$WORK/build-ios8.log"
STAGE=$(mktemp -d "$WORK/package.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
APP="$STAGE/Payload/jellyold.app"
FW="$APP/Frameworks"
rm -f "$FW/libswiftMetal.dylib"
for f in "$FW"/*.dylib; do
  [ -f "$f" ] || continue
  name=$(basename "$f")
  [ -f "$RUNTIME/$name" ] || { echo "Missing Swift 5.1.5 runtime: $name" >&2; exit 1; }
  cp "$RUNTIME/$name" "$f"
  lipo "$f" -verify_arch armv7
  vtool -set-version-min ios 8.0 8.0 -output "$f" "$f"
  codesign --force --sign - "$f"
done
vtool -set-version-min ios 8.0 8.0 -output "$APP/jellyold" "$APP/jellyold"
/usr/libexec/PlistBuddy -c 'Set :MinimumOSVersion 8.0' "$APP/Info.plist"
if [ "$MODE" = dev ]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier rousseaddict.jellyold.dev' "$APP/Info.plist"
  if /usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$APP/Info.plist" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName Jellyold Dev' "$APP/Info.plist"
  else
    /usr/libexec/PlistBuddy -c 'Add :CFBundleDisplayName string Jellyold Dev' "$APP/Info.plist"
  fi
fi
if ! /usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes:0' "$APP/Info.plist" >/dev/null 2>&1; then
  /usr/libexec/PlistBuddy -c 'Delete :UIBackgroundModes' "$APP/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c 'Add :UIBackgroundModes array' -c 'Add :UIBackgroundModes:0 string audio' "$APP/Info.plist"
fi
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
lipo "$APP/jellyold" -verify_arch armv7
(cd "$STAGE" && zip -qry "$STAGE/$IPA_NAME" Payload)
mv -f "$STAGE/$IPA_NAME" "$WORK/$IPA_NAME"
echo "IPA: $WORK/$IPA_NAME"
