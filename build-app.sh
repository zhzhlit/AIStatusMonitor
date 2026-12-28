#!/bin/bash
# Build AIStatusMonitor.app from single-file main.swift.
# Usage: ./build-app.sh [--install]   (--install copies to /Applications)
set -euo pipefail
cd "$(dirname "$0")"

APP="AIStatusMonitor.app"
ARCH="$(uname -m)"

mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -target "${ARCH}-apple-macos13.0" -lsqlite3 \
    -o "$APP/Contents/MacOS/AIStatusMonitor" main.swift
codesign --force --deep --sign - "$APP"
echo "Built $APP"

if [ "${1:-}" = "--install" ]; then
    rm -rf "/Applications/$APP"
    cp -R "$APP" /Applications/
    echo "Installed to /Applications/$APP"
fi
