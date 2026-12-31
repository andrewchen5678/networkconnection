#!/bin/sh
# Builds StreamCheck.app next to this script. Needs only the Command Line Tools.
set -e
cd "$(dirname "$0")"
app=StreamCheck.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.streamcheck</string>
    <key>CFBundleName</key><string>StreamCheck</string>
    <key>CFBundleExecutable</key><string>StreamCheck</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
    <key>NSLocalNetworkUsageDescription</key>
    <string>StreamCheck connects to the LAN stream set in its Settings to check your local network.</string>
</dict>
</plist>
EOF
swiftc -O -parse-as-library -target "$(uname -m)-apple-macos15.0" \
    StreamCheck.swift -o "$app/Contents/MacOS/StreamCheck"
codesign --force --sign - "$app"
touch "$app"    # a new date, so macOS drops the icon it cached for the last build
echo "Built $PWD/$app"
