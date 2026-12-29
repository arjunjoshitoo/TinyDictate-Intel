#!/bin/sh
# Package the app. Release signing is separate so contributors need no private key.
set -eu
cd "$(dirname "$0")"
# Never embed a local developer certificate or legacy bundle ID in the DMG.
LOCAL_BUNDLE_ID= SIGN_IDENTITY=- ./build.sh
app=build/TinyDictate.app
codesign --verify --deep --strict "$app"
codesign -dv "$app" 2>&1 | grep -qx 'Signature=adhoc'
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = \
     "$(plutil -extract CFBundleIdentifier raw Resources/Info.plist)"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
OUT="dist/TinyDictate-$VERSION.dmg"
mkdir -p dist
if [ ! -x build/dmg-env/bin/dmgbuild ]; then
    python3 -m venv build/dmg-env
    build/dmg-env/bin/pip install dmgbuild==1.6.5
fi
xcrun swift scripts/Background.swift
build/dmg-env/bin/dmgbuild -s scripts/dmg.py "Tiny Dictate" "$OUT"
hdiutil verify "$OUT" >/dev/null
echo "Packaged $OUT"
