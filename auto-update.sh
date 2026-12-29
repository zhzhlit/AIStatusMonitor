#!/bin/bash
# Runs via launchd whenever ~/.ai-status-probe/app/incoming changes.
# Muse drops new main.swift / probe.py / auto-update.sh there; this
# rebuilds + relaunches, signing with a stable local self-signed
# certificate so TCC grants (Accessibility) survive rebuilds.
set -u
APP_HOME="$HOME/.ai-status-probe/app"
INCOMING="$APP_HOME/incoming"
LOG="$APP_HOME/auto-update.log"
exec >>"$LOG" 2>&1
echo "=== $(date '+%F %T') auto-update triggered ==="
sleep 1  # let file writes settle

# Simple lock so overlapping triggers don't race.
LOCK="$APP_HOME/.update.lock"
if ! mkdir "$LOCK" 2>/dev/null; then echo "another update running, skip"; exit 0; fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

changed=0
if [ -f "$INCOMING/main.swift" ] && ! cmp -s "$INCOMING/main.swift" "$APP_HOME/main.swift"; then
    cp "$INCOMING/main.swift" "$APP_HOME/main.swift"; changed=1; echo "main.swift updated"
fi
if [ -f "$INCOMING/probe.py" ] && ! cmp -s "$INCOMING/probe.py" "$HOME/.ai-status-probe/probe.py"; then
    cp "$INCOMING/probe.py" "$HOME/.ai-status-probe/probe.py"; echo "probe.py updated"
fi
if [ -f "$INCOMING/auto-update.sh" ] && ! cmp -s "$INCOMING/auto-update.sh" "$APP_HOME/auto-update.sh"; then
    cp "$INCOMING/auto-update.sh" "$APP_HOME/auto-update.sh"
    chmod +x "$APP_HOME/auto-update.sh"; changed=1; echo "auto-update.sh updated"
fi
[ "$changed" = "0" ] && { echo "no monitor change"; exit 0; }

cd "$APP_HOME" || exit 1
ARCH="$(uname -m)"
mkdir -p AIStatusMonitor.app/Contents/MacOS
if ! swiftc -O -target "${ARCH}-apple-macos13.0" \
        -o AIStatusMonitor.app/Contents/MacOS/AIStatusMonitor main.swift; then
    echo "BUILD FAILED - keeping old version running"
    exit 1
fi

# Stable bundle id (part of the TCC identity).
PLIST="AIStatusMonitor.app/Contents/Info.plist"
if [ -f "$PLIST" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.zh.aistatusmonitor" "$PLIST" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.zh.aistatusmonitor" "$PLIST" 2>/dev/null \
        || true
fi

# --- Stable local signing identity -------------------------------------
# Dedicated keychain + self-signed code-signing cert, created once.
# Signing with the same cert keeps the designated requirement stable,
# so Accessibility/TCC grants persist across rebuilds.
SIGN_NAME="AIStatusMonitor Local Signing"
KEYCHAIN="$APP_HOME/signing.keychain-db"
PASS_FILE="$APP_HOME/.signing-pass"
sign_ok=0
if [ ! -f "$PASS_FILE" ]; then
    ( umask 077; openssl rand -hex 24 > "$PASS_FILE" )
fi
KC_PASS="$(cat "$PASS_FILE")"
if [ ! -f "$KEYCHAIN" ]; then
    echo "creating signing keychain + certificate"
    TMPD="$(mktemp -d)"
    if security create-keychain -p "$KC_PASS" "$KEYCHAIN" \
        && openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
            -keyout "$TMPD/key.pem" -out "$TMPD/cert.pem" \
            -subj "/CN=$SIGN_NAME" \
            -addext "basicConstraints=critical,CA:false" \
            -addext "keyUsage=critical,digitalSignature" \
            -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1 \
        && openssl pkcs12 -export -inkey "$TMPD/key.pem" -in "$TMPD/cert.pem" \
            -out "$TMPD/signing.p12" -passout "pass:$KC_PASS" >/dev/null 2>&1 \
        && security import "$TMPD/signing.p12" -k "$KEYCHAIN" -P "$KC_PASS" \
            -T /usr/bin/codesign >/dev/null 2>&1; then
        security set-keychain-settings "$KEYCHAIN" 2>/dev/null || true
        echo "signing identity created"
    else
        echo "signing identity creation FAILED"
        rm -f "$KEYCHAIN"
    fi
    rm -rf "$TMPD"
fi
if [ -f "$KEYCHAIN" ]; then
    security unlock-keychain -p "$KC_PASS" "$KEYCHAIN" 2>/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: \
        -s -k "$KC_PASS" "$KEYCHAIN" >/dev/null 2>&1 || true
    if codesign --force --deep --keychain "$KEYCHAIN" \
            --sign "$SIGN_NAME" AIStatusMonitor.app; then
        sign_ok=1; echo "signed with stable identity"
    else
        echo "stable signing FAILED, falling back to ad-hoc"
    fi
fi
if [ "$sign_ok" = "0" ]; then
    codesign --force --deep --sign - AIStatusMonitor.app 2>/dev/null || true
fi

pkill -x AIStatusMonitor 2>/dev/null; sleep 0.5
open AIStatusMonitor.app
echo "rebuilt and relaunched OK"
