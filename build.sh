#!/bin/sh
# Builds ~/Applications/UsageBar.app (with icon) and registers it to start at login.
set -e
cd "$(dirname "$0")"
app="$HOME/Applications/UsageBar.app"
agent="$HOME/Library/LaunchAgents/local.usagebar.plist"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc -O UsageBar.swift -o "$app/Contents/MacOS/UsageBar"
"$app/Contents/MacOS/UsageBar" --selftest

# App icon: the app renders its own 1024px PNG, then scale into an .icns
tmp=$(mktemp -d)
"$app/Contents/MacOS/UsageBar" --icon "$tmp/1024.png"
mkdir "$tmp/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$tmp/1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$tmp/1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$tmp/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp "$tmp/1024.png" icon.png
rm -rf "$tmp"

cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>UsageBar</string>
<key>CFBundleIdentifier</key><string>local.usagebar</string>
<key>CFBundleName</key><string>UsageBar</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSUIElement</key><true/>
</dict></plist>
EOF
touch "$app" # nudge Finder's icon cache

# Start at login via `open` (not the binary) so a manual launch never makes a second instance.
mkdir -p "$(dirname "$agent")"
cat > "$agent" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.usagebar</string>
<key>ProgramArguments</key><array><string>/usr/bin/open</string><string>$app</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
EOF
plutil -lint "$agent"
echo "built $app"
