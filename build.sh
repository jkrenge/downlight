#!/bin/bash
# Usage: ./build.sh            build Release into ./build
#        ./build.sh install    build, copy to ~/Applications, register with LaunchServices and Quick Look
#        ./build.sh appstore   archive sandboxed, signed for team W7QGTVUD84, and upload to App Store Connect
#        ./build.sh release    archive signed with Developer ID, notarize, and zip for a GitHub release and Homebrew
set -euo pipefail
cd "$(dirname "$0")"
command -v xcodegen >/dev/null || export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v xcodegen >/dev/null || { echo "xcodegen not found: brew install xcodegen" >&2; exit 1; }

xcodegen generate --quiet

if [[ "${1:-}" == "appstore" || "${1:-}" == "release" ]]; then
    # The App Store requires App Sandbox; other builds stay unsandboxed so downlight:// links can open any path.
    entitlements=""
    [[ "$1" == "appstore" ]] && entitlements=App/Downlight.entitlements
    xcodebuild -project Downlight.xcodeproj -scheme Downlight -configuration Release \
        -archivePath build/Downlight.xcarchive archive -allowProvisioningUpdates -quiet \
        CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM=W7QGTVUD84 \
        APP_ENTITLEMENTS="$entitlements" \
        CURRENT_PROJECT_VERSION="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
    if [[ "$1" == "appstore" ]]; then
        xcodebuild -exportArchive -archivePath build/Downlight.xcarchive -exportOptionsPlist ExportOptions.plist \
            -exportPath build/export -allowProvisioningUpdates
        exit
    fi
    # Xcode signs with Developer ID and notarizes, using the Apple ID in Xcode > Settings > Accounts.
    sed 's/app-store-connect/developer-id/' ExportOptions.plist > build/developer-id.plist
    xcodebuild -exportArchive -archivePath build/Downlight.xcarchive -exportOptionsPlist build/developer-id.plist \
        -exportPath build/export -allowProvisioningUpdates
    echo "Waiting for Apple to notarize (usually a few minutes)..."
    rm -rf build/notarized
    for _ in $(seq 60); do
        xcodebuild -exportNotarizedApp -archivePath build/Downlight.xcarchive -exportPath build/notarized >/dev/null 2>&1 && break
        sleep 20
    done
    spctl --assess --type execute build/notarized/Downlight.app
    version=$(plutil -extract CFBundleShortVersionString raw build/notarized/Downlight.app/Contents/Info.plist)
    zip="build/Downlight-$version.zip"
    rm -f "$zip"
    ditto -c -k --keepParent build/notarized/Downlight.app "$zip"
    shasum -a 256 "$zip"
    echo "Publish: gh release create v$version $zip --title $version --generate-notes"
    echo "Then set version and sha256 in jkrenge/homebrew-tap, Casks/downlight.rb"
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
