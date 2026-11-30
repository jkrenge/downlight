#!/bin/bash
# Usage: ./build.sh            build Release into ./build
#        ./build.sh install    build, copy to ~/Applications, register with LaunchServices and Quick Look
set -euo pipefail
cd "$(dirname "$0")"
command -v xcodegen >/dev/null || export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v xcodegen >/dev/null || { echo "xcodegen not found: brew install xcodegen" >&2; exit 1; }

xcodegen generate --quiet
xcodebuild -project Downlight.xcodeproj -scheme Downlight -configuration Release \
    -derivedDataPath build build -quiet
app="$PWD/build/Build/Products/Release/Downlight.app"
echo "$app"

if [[ "${1:-}" == "install" ]]; then
    dest="$HOME/Applications/Downlight.app"
    mkdir -p "$HOME/Applications"
    rm -rf "$dest"
    cp -R "$app" "$dest"
    lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    # Launching the build copy registers it too; drop it so the installed copy owns the bundle ids.
    "$lsregister" -u "$app" 2>/dev/null || true
    "$lsregister" -f "$dest"
    # lsregister alone leaves the preview extension unregistered until the app is first launched.
    pluginkit -a "$dest/Contents/PlugIns/DownlightPreview.appex"
    qlmanage -r
    echo "Installed $dest"
fi
