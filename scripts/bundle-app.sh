#!/bin/zsh
# Builds Bucketeer with SwiftPM and assembles a sandboxed, ad-hoc signed build/Bucketeer.app.
#
# Usage: scripts/bundle-app.sh [debug|release]      (default: debug)
# Env:   BUNDLE_ID (default eu.bucketeer.Bucketeer), VERSION (default 0.1.0), BUILD_NUMBER (default 1),
#        SIGN_IDENTITY (default "-" = ad-hoc), DEVELOPER_DIR (default /Applications/Xcode.app/Contents/Developer)
set -euo pipefail

CONFIG="${1:-debug}"
BUNDLE_ID="${BUNDLE_ID:-eu.bucketeer.Bucketeer}"
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "▸ Building ($CONFIG)…"
swift build -c "$CONFIG" --product Bucketeer
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="$ROOT/build/Bucketeer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Bucketeer" "$APP/Contents/MacOS/Bucketeer"
# SwiftPM stamps the binary with the deployment target as its SDK version (sdk 15.0), which makes
# macOS run the app in appearance-compatibility mode: no Liquid Glass, toolbar band misaligned by a few
# points over the sidebar/inspector. Stamp the real SDK the binary was built against.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
vtool -set-build-version macos 15.0 "$SDK_VERSION" -replace \
    -output "$APP/Contents/MacOS/Bucketeer" "$APP/Contents/MacOS/Bucketeer"
# SwiftPM resource bundles, if any target gains resources later.
for bundle in "$BIN_DIR"/*.bundle(N); do cp -R "$bundle" "$APP/Contents/Resources/"; done

# App icon (review N1-3, spec 18). The designer delivers Resources/AppIcon/AppIcon.icns (macOS 15 and later);
# without it the bundle is still built, with the system placeholder icon.
ICON_PLIST=""
ICON_SRC="$ROOT/Resources/AppIcon/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$APP/Contents/Resources/AppIcon.icns"
    ICON_PLIST="<key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>"
    echo "▸ App icon: Resources/AppIcon/AppIcon.icns"
fi
# Icon Composer file (Liquid Glass icon on macOS 26+, spec 18.5): compiled into Assets.car when present; optional
# (actool ships only with full Xcode).
ICON_COMPOSER="$ROOT/Resources/AppIcon/AppIcon.icon"
if [[ -d "$ICON_COMPOSER" ]]; then
    if xcrun actool "$ICON_COMPOSER" --compile "$APP/Contents/Resources" --app-icon AppIcon \
           --platform macosx --minimum-deployment-target 15.0 \
           --output-partial-info-plist "$ROOT/build/AppIcon-partial.plist" >"$ROOT/build/actool.log" 2>&1; then
        echo "▸ App icon: Resources/AppIcon/AppIcon.icon → Assets.car"
        # actool also writes an AppIcon.icns; the designer's macOS 15 variant wins when there is one.
        if [[ -f "$ICON_SRC" ]]; then cp "$ICON_SRC" "$APP/Contents/Resources/AppIcon.icns"; fi
        if [[ -z "$ICON_PLIST" ]]; then
            ICON_PLIST="<key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>"
        fi
    else
        echo "⚠︎ actool couldn’t compile Resources/AppIcon/AppIcon.icon (see build/actool.log) — skipped." >&2
    fi
fi
if [[ -z "$ICON_PLIST" ]]; then
    echo "⚠︎ No Resources/AppIcon/AppIcon.icns — the app uses the placeholder icon." >&2
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>Bucketeer</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Bucketeer</string>
    <key>CFBundleDisplayName</key><string>Bucketeer</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSSupportsAutomaticTermination</key><false/>
    <key>NSHumanReadableCopyright</key><string>Bucketeer</string>
    <key>NSLocalNetworkUsageDescription</key><string>Bucketeer connects to S3 servers on your local network, such as a NAS or a MinIO server.</string>
    ${ICON_PLIST}
    <!-- Plain HTTP endpoints are allowed only after explicit per-account consent in the app (spec 9.4). -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key><true/>
    </dict>
</dict>
</plist>
PLIST

ENTITLEMENTS="$ROOT/build/Bucketeer.entitlements"
cat > "$ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key><true/>
    <key>com.apple.security.network.client</key><true/>
    <!-- The SSH tunnel runs a local SOCKS5 listener on 127.0.0.1. -->
    <key>com.apple.security.network.server</key><true/>
    <key>com.apple.security.files.user-selected.read-write</key><true/>
    <key>com.apple.security.files.downloads.read-write</key><true/>
    <key>com.apple.security.files.bookmarks.app-scope</key><true/>
    <!-- 1Password SSH agent socket (allowed for Developer ID distribution). -->
    <key>com.apple.security.temporary-exception.files.home-relative-path.read-write</key>
    <array>
        <string>/Library/Group Containers/2BUA8C4S2C.com.1password/t/</string>
    </array>
</dict>
</plist>
PLIST

echo "▸ Signing ($SIGN_IDENTITY)…"
# Ad-hoc signatures get a cdhash-only designated requirement, so every rebuild looks like a new app to
# privacy settings (Local Network, Keychain prompts). Pin the requirement to the bundle ID for ad-hoc builds.
REQUIREMENT_ARGS=()
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    REQUIREMENT_ARGS=(--requirements "=designated => identifier \"${BUNDLE_ID}\"")
fi
codesign --force --sign "$SIGN_IDENTITY" --options runtime --entitlements "$ENTITLEMENTS" --timestamp=none \
    "${REQUIREMENT_ARGS[@]}" "$APP"
codesign --verify --strict "$APP"
echo "✓ $APP"
