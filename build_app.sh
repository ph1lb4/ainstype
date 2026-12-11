#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

VERSION="0.10.0"
APP_NAME="ainstype"
BUNDLE_NAME="${APP_NAME}.app"
SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
# Sparkle update key: stored in the login Keychain under this account (see README, Updates).
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-ainstype}"
# Override with your own when building from a fork:
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" TEAM_ID=TEAMID ./build_app.sh
IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Soon Up GmbH (6A2SZH3VT5)}"
TEAM_ID="${TEAM_ID:-6A2SZH3VT5}"
ENTITLEMENTS="Entitlements.plist"
INFO_PLIST="Info.plist"

BUILD_DIR=".build/release"
DIST_DIR="dist"
APP_DIR="${DIST_DIR}/${BUNDLE_NAME}"

echo "=== Building ${APP_NAME} (release) ==="
swift build -c release --arch arm64

if [ ! -f "${BUILD_DIR}/AinstypeApp" ]; then
    echo "ERROR: ${BUILD_DIR}/AinstypeApp not found"
    exit 1
fi

echo ""
echo "=== Creating .app bundle ==="

rm -rf "${DIST_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

# Copy binary
cp "${BUILD_DIR}/AinstypeApp" "${APP_DIR}/Contents/MacOS/AinstypeApp"

# Copy Info.plist
cp "${INFO_PLIST}" "${APP_DIR}/Contents/Info.plist"

# Embed Sparkle (auto-update). The binary looks for it in Contents/Frameworks.
mkdir -p "${APP_DIR}/Contents/Frameworks"
cp -R "${BUILD_DIR}/Sparkle.framework" "${APP_DIR}/Contents/Frameworks/"
install_name_tool -add_rpath "@executable_path/../Frameworks" "${APP_DIR}/Contents/MacOS/AinstypeApp"

# Copy app icon
cp "AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"

# Speech detector model (Silero VAD, MIT), looked up in Contents/Resources
cp -R "${BUILD_DIR}/AinstypeApp_AinstypeCore.bundle/Contents/Resources/silero-vad.mlmodelc" "${APP_DIR}/Contents/Resources/"

# Create PkgInfo
echo -n "APPL????" > "${APP_DIR}/Contents/PkgInfo"

# Bundle WhisperKit model (eliminates first-run download)
BUNDLE_MODEL="${BUNDLE_MODEL:-ask}"
MODEL_NAME="openai_whisper-large-v3-v20240930_turbo_632MB"
MODEL_CACHE="${HOME}/Documents/huggingface/models/argmaxinc/whisperkit-coreml/${MODEL_NAME}"

if [ "${BUNDLE_MODEL}" = "ask" ]; then
    read -p "Bundle WhisperKit model (~616MB)? [Y/n] " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Nn]$ ]]; then
        BUNDLE_MODEL="no"
    else
        BUNDLE_MODEL="yes"
    fi
fi

if [ "${BUNDLE_MODEL}" = "yes" ]; then
    if [ -d "${MODEL_CACHE}" ]; then
        echo "Bundling WhisperKit model from cache..."
        MODEL_DEST="${APP_DIR}/Contents/Resources/Models/${MODEL_NAME}"
        mkdir -p "${MODEL_DEST}"
        cp -R "${MODEL_CACHE}/"* "${MODEL_DEST}/"
        MODEL_SIZE=$(du -sh "${MODEL_DEST}" | cut -f1)
        echo "Model size: ${MODEL_SIZE}"
    else
        echo "ERROR: Model not found at ${MODEL_CACHE}"
        echo "Run the app once to download the model, then rebuild."
        exit 1
    fi
else
    echo "Skipping model bundle — users will download on first run."
fi

# The slim build is the one auto-updates download, so it gets its own name.
if [ "${BUNDLE_MODEL}" = "yes" ]; then
    DMG_NAME="${APP_NAME}-${VERSION}.dmg"
else
    DMG_NAME="${APP_NAME}-${VERSION}-no-model.dmg"
fi

BINARY_SIZE=$(du -sh "${APP_DIR}/Contents/MacOS/AinstypeApp" | cut -f1)
echo "Binary size: ${BINARY_SIZE}"

echo ""
echo "=== Code signing ==="

if ! security find-identity -v -p codesigning | grep -q "${IDENTITY}"; then
    echo "ERROR: signing identity not found in keychain:"
    echo "  ${IDENTITY}"
    echo "Set your own when building from a fork (see top of this script):"
    echo "  SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' TEAM_ID=TEAMID ./build_app.sh"
    echo "List available identities with: security find-identity -v -p codesigning"
    exit 1
fi

# Sign Sparkle's helpers inside-out (not --deep, which would give them the app's entitlements).
SPARKLE="${APP_DIR}/Contents/Frameworks/Sparkle.framework"
sign() { codesign --force --sign "${IDENTITY}" --options runtime --timestamp "$@"; }
sign "${SPARKLE}/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "${SPARKLE}/Versions/B/XPCServices/Downloader.xpc"
sign "${SPARKLE}/Versions/B/Autoupdate"
sign "${SPARKLE}/Versions/B/Updater.app"
sign "${SPARKLE}"

sign --entitlements "${ENTITLEMENTS}" "${APP_DIR}"

codesign --verify --deep --strict "${APP_DIR}"
echo "Signature OK"

echo ""
echo "=== Creating ${DMG_NAME} ==="

rm -f "${DMG_NAME}"

if command -v create-dmg &> /dev/null; then
    create-dmg \
        --volname "${APP_NAME}" \
        --app-drop-link 400 185 \
        --window-pos 200 120 \
        --window-size 600 400 \
        --hide-extension "${BUNDLE_NAME}" \
        "${DMG_NAME}" \
        "${APP_DIR}"
else
    echo "(install create-dmg for a nicer DMG: brew install create-dmg)"
    hdiutil create -srcfolder "${APP_DIR}" \
        -volname "${APP_NAME}" \
        -fs HFS+ \
        -format UDZO \
        "${DMG_NAME}"
fi

echo ""
echo "=== Notarizing ==="
echo "(Requires keychain profile 'ainstype-notary')"
echo "Store credentials with:"
echo "  xcrun notarytool store-credentials 'ainstype-notary' \\"
echo "    --apple-id YOUR_APPLE_ID --team-id ${TEAM_ID} --password APP_SPECIFIC_PASSWORD"
echo ""

read -p "Notarize now? [y/N] " -n 1 -r
echo
if [[ $REPLY =~ ^[Yy]$ ]]; then
    xcrun notarytool submit "${DMG_NAME}" \
        --keychain-profile "ainstype-notary" \
        --wait

    echo ""
    echo "=== Stapling ==="
    xcrun stapler staple "${DMG_NAME}"

    # Update feed: built from the slim DMG only, after stapling (it signs the final file).
    if [ "${BUNDLE_MODEL}" != "yes" ]; then
        echo ""
        echo "=== Creating update feed (appcast.xml) ==="
        FEED_URL=$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "${INFO_PLIST}")
        REPO_URL="${FEED_URL%/releases/latest/download/*}"
        FEED_DIR=$(mktemp -d)
        cp "${DMG_NAME}" "${FEED_DIR}/"
        "${SPARKLE_BIN}/generate_appcast" --account "${SPARKLE_ACCOUNT}" \
            --download-url-prefix "${REPO_URL}/releases/download/v${VERSION}/" \
            --link "${REPO_URL}/releases" \
            --full-release-notes-url "${REPO_URL}/releases/tag/v${VERSION}" \
            -o appcast.xml "${FEED_DIR}"
        rm -rf "${FEED_DIR}"
        # generate_appcast only warns on a key mismatch, and installed apps reject such a feed.
        if ! grep -q 'sparkle:edSignature=' appcast.xml; then
            echo "ERROR: appcast.xml has no signature. The Keychain key does not match SUPublicEDKey."
            exit 1
        fi
        echo "Feed: $(pwd)/appcast.xml (upload it with ${DMG_NAME})"
    fi
fi

echo ""
echo "=== Done ==="
echo "App: $(pwd)/${APP_DIR}"
echo "DMG: $(pwd)/${DMG_NAME}"
echo ""
echo "Binary size: ${BINARY_SIZE}"
echo "To test: open ${APP_DIR}"
