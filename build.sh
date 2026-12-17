#!/bin/bash
# Builds Define.app from Sources/. Needs the Xcode Command Line Tools.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/Define.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "compiling..."
# Pin the deployment target: the toolchain's default is newer than the OS here,
# which makes LaunchServices refuse to open the app (-10825).
TARGET="$(uname -m)-apple-macosx13.0"
swiftc -O -swift-version 5 -target "$TARGET" "$DIR/Sources/main.swift" \
  -o "$APP/Contents/MacOS/Define" \
  -framework AppKit -framework SwiftUI -framework Carbon -framework CoreServices \
  -framework ServiceManagement -framework AVFoundation

cp "$DIR/Info.plist" "$APP/Contents/Info.plist"
# Sign with a self-made certificate kept in .signing/ rather than ad hoc. An ad-hoc signature
# changes with every build, and macOS then silently drops the Accessibility permission.
SIGN="$DIR/.signing"
KEYCHAIN="$SIGN/define.keychain-db"
IDENTITY="Define Local Signing"
if [ ! -f "$KEYCHAIN" ]; then
  echo "creating signing certificate..."
  mkdir -p "$SIGN"
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$IDENTITY" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$SIGN/key.pem" -out "$SIGN/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$SIGN/key.pem" -in "$SIGN/cert.pem" -out "$SIGN/id.p12" -passout pass:define
  security create-keychain -p define "$KEYCHAIN"
  security set-keychain-settings "$KEYCHAIN"   # no auto-lock
  security import "$SIGN/id.p12" -k "$KEYCHAIN" -P define -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k define "$KEYCHAIN" >/dev/null
  rm "$SIGN/key.pem" "$SIGN/id.p12"
fi
security unlock-keychain -p define "$KEYCHAIN"
codesign --force --keychain "$KEYCHAIN" --sign "$IDENTITY" "$APP"
echo "built $APP"
