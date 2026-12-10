#!/bin/zsh
# Builds DadFinder.app into the project root.
set -e
cd "$(dirname "$0")"

swift build -c release

# build.noindex: Spotlight and Launchpad skip it, so only the installed copy shows up.
APP=../build.noindex/PeopleFinder.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/DadFinder "$APP/Contents/MacOS/DadFinder"

# Compile the CoreML model into the bundle (skip if already compiled).
if [ ! -d Resources/ArcFace.mlmodelc ]; then
  mkdir -p Resources
  xcrun coremlcompiler compile ../tools/ArcFace.mlpackage Resources/
fi
cp -R Resources/ArcFace.mlmodelc "$APP/Contents/Resources/"

# App icon, rendered from Icon/AppIcon.svg when the SVG is newer.
if [ ! -f Resources/AppIcon.icns ] || [ Icon/AppIcon.svg -nt Resources/AppIcon.icns ]; then
  swift Icon/make_icns.swift Icon/AppIcon.svg Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>PeopleFinder</string>
  <key>CFBundleDisplayName</key><string>People Finder</string>
  <key>CFBundleIdentifier</key><string>local.mejohn.peoplefinder</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>DadFinder</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF

codesign --force --deep -s - "$APP"
echo "Built $(cd .. && pwd)/build.noindex/PeopleFinder.app"
