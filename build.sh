#!/bin/sh
# Build TinyDictate.app, linking the static tinyasr library.
#   TINYASR=/path/to/tinyasr   (default: ../tinyasr)
#   MODEL=en-ru-uk             model file stem in tinyasr/models
#   ARCH=x86_64|arm64          target architecture (default: this Mac's)
set -eu

ROOT="$(cd "$(dirname "$0")" && pwd)"
TINYASR="${TINYASR:-$ROOT/../tinyasr}"
MODEL="${MODEL:-en-ru-uk}"
ARCH="${ARCH:-$(uname -m)}"
APP="$ROOT/build/TinyDictate.app"
RES="$APP/Contents/Resources"

if [ ! -f "$TINYASR/target/release/libtinyasr.a" ]; then
  echo "libtinyasr.a not found; building tinyasr first..." >&2
  (cd "$TINYASR" && cargo build --release --features c-api)
fi

SDK=$("$ROOT/scripts/sparkle.sh")
mkdir -p "$APP/Contents/Frameworks"
ditto "$SDK/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
mkdir -p "$APP/Contents/MacOS" "$RES/models"

xcrun swiftc -O -swift-version 5 -target "$ARCH-apple-macosx15.0" \
  -import-objc-header "$ROOT/Sources/bridging.h" \
  -Xcc -I"$TINYASR/include" \
  -L "$TINYASR/target/release" -ltinyasr \
  -F"$SDK" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -framework AppKit -framework AVFoundation -framework ApplicationServices -framework CoreGraphics \
  -o "$APP/Contents/MacOS/TinyDictate" \
  "$ROOT"/Sources/*.swift

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
if [ -n "${LOCAL_BUNDLE_ID:-}" ]; then
  if [ "$LOCAL_BUNDLE_ID" != "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" ]; then
    plutil -replace SUFeedURL -string 'https://github.com/arjunjoshitoo/TinyDictate-Intel/releases/latest/download/appcast.xml' "$APP/Contents/Info.plist"
  fi
  plutil -replace CFBundleIdentifier -string "$LOCAL_BUNDLE_ID" "$APP/Contents/Info.plist"
fi
cp "$ROOT/Resources/AppIcon.icns" "$ROOT/Resources/Mark.svg" "$RES/"
ditto "$ROOT/Resources/Integrations" "$RES/Integrations"
mkdir -p "$RES/sounds"
cp "$ROOT"/Resources/sounds/*.wav "$RES/sounds/"
mkdir -p "$RES/Licenses"
cp "$SDK/LICENSE" "$RES/Licenses/Sparkle.txt"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$RES/Licenses/"
cp "$ROOT"/LICENSES/* "$RES/Licenses/"

gzip -dc "$TINYASR/models/$MODEL.tzf.gz" > "$RES/models/model.tzf"
gzip -dc "$TINYASR/models/silero_vad.onnx.gz" > "$RES/models/silero_vad.onnx"
gzip -dc "$TINYASR/models/tinypar.tpar.gz" > "$RES/models/tinypar.tpar"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/"Apple Development: / {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  echo "No signing identity found. Using ad hoc signing." >&2
  IDENTITY=-
fi
# codesign takes its identifier from the built Info.plist.
codesign --force --sign "$IDENTITY" "$APP"
echo "Built $APP (model: $MODEL, arch: $ARCH)"
