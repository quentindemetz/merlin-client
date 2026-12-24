#!/bin/sh
# Builds build/Merlin.app (release, ad-hoc signed). Needs only the Xcode
# Command Line Tools. Usage: ./build-app.sh [--install]  (--install copies it
# to /Applications)
set -e
cd "$(dirname "$0")"

# Optimized, but file by file rather than whole-module: a change then only
# recompiles what it touches (seconds instead of half a minute).
flags="-c release -Xswiftc -no-whole-module-optimization"
swift build $flags --product Merlin
bin="$(swift build $flags --show-bin-path)/Merlin"

# The icon only changes with its sources: keep the last one.
icns=build/AppIcon.icns
if [ ! -s "$icns" ] || [ Resources/AppIcon.svg -nt "$icns" ] || [ Resources/make-icon.swift -nt "$icns" ]; then
  iconset=build/AppIcon.iconset
  rm -rf "$iconset"
  mkdir -p build
  swift Resources/make-icon.swift "$iconset"
  iconutil -c icns "$iconset" -o "$icns"
  rm -rf "$iconset"
fi

app=build/Merlin.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/Merlin"
cp Resources/Info.plist "$app/Contents/Info.plist"
# MerlinCore's resources (section covers), found by SpeakerPlaylist.
cp -R "$(dirname "$bin")/Merlin_MerlinCore.bundle" "$app/Contents/Resources/"
cp "$icns" "$app/Contents/Resources/AppIcon.icns"

# Ad-hoc signature: enough for Location Services to remember the permission.
codesign --force --sign - --timestamp=none "$app"
echo "Built $(pwd)/$app"

if [ "$1" = "--install" ]; then
  rm -rf /Applications/Merlin.app
  cp -R "$app" /Applications/
  echo "Installed /Applications/Merlin.app"
fi
