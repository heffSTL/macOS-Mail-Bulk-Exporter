#!/bin/bash
# Builds "Mail Exporter.app" without needing an Xcode project.
# Usage:   ./build_app.sh                 (ad-hoc signed, fine for your own Mac)
#          SIGN_ID="Apple Development: Your Name (TEAMID)" ./build_app.sh
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Mail Exporter.app"
ARCH="$(uname -m)"
SIGN_ID="${SIGN_ID:--}"

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling Swift ($ARCH)..."
swiftc -O -swift-version 5 -parse-as-library \
  -target "${ARCH}-apple-macos13.0" \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/MailExporter"

cp Info.plist "$APP/Contents/Info.plist"
cp Resources/export_mail.py "$APP/Contents/Resources/export_mail.py"

echo "Building icon..."
iconutil -c icns Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

echo "Signing..."
codesign --force --deep --sign "$SIGN_ID" "$APP"

echo
echo "Built: $(pwd)/$APP"
echo "Next: drag it to Applications, open it, and grant Full Disk Access (see README.txt)."
