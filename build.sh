#!/bin/bash
set -e

APP_NAME="TrackpadGestures"
BUILD_DIR="build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"

rm -rf "$BUILD_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
cp Info.plist "$APP_BUNDLE/Contents/Info.plist"

mkdir -p "$BUILD_DIR/tmp" "$BUILD_DIR/ModuleCache"
export TMPDIR="$PWD/$BUILD_DIR/tmp"

swiftc \
    -O \
    -j $(sysctl -n hw.ncpu) \
    -num-threads $(sysctl -n hw.ncpu) \
    -module-cache-path "$BUILD_DIR/ModuleCache" \
    -import-objc-header Sources/MultitouchBridge.h \
    -F /System/Library/PrivateFrameworks -framework MultitouchSupport \
    -framework Cocoa -framework CoreAudio \
    Sources/main.swift \
    Sources/GestureEngine.swift \
    Sources/WindowEngine.swift \
    Sources/SwitcherPanel.swift \
    Sources/KeyInterceptor.swift \
    -o "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

codesign --force --deep --sign "Personal Dev Sign" "$APP_BUNDLE"

echo ""
echo "Built: $APP_BUNDLE"
