#!/bin/bash
# Usage: ./build.sh            build Release into ./build
#        ./build.sh install    build, copy to ~/Applications, register with LaunchServices and Quick Look
#        ./build.sh appstore   archive sandboxed, signed for team W7QGTVUD84, and upload to App Store Connect
set -euo pipefail
cd "$(dirname "$0")"
command -v xcodegen >/dev/null || export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v xcodegen >/dev/null || { echo "xcodegen not found: brew install xcodegen" >&2; exit 1; }

xcodegen generate --quiet

if [[ "${1:-}" == "appstore" ]]; then
    # The App Store requires App Sandbox; local builds stay unsandboxed so downlight:// links can open any path.
    # The override reaches both targets, which is fine: the extension's entitlements are identical.
    xcodebuild -project Downlight.xcodeproj -scheme Downlight -configuration Release \
        -archivePath build/Downlight.xcarchive archive -allowProvisioningUpdates -quiet \
        CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM=W7QGTVUD84 \
        CODE_SIGN_ENTITLEMENTS=App/Downlight.entitlements \
        CURRENT_PROJECT_VERSION="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
    xcodebuild -exportArchive -archivePath build/Downlight.xcarchive -exportOptionsPlist ExportOptions.plist \
        -exportPath build/export -allowProvisioningUpdates
    exit
fi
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
