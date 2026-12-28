#!/bin/bash
set -euo pipefail

# MortalLoom - Local TestFlight Deploy
#
# Usage: ./deploy.sh [--skip-tests] [--ios] [--macos] [--watch] [--all]
#
#   Default (no platform flag): every platform the project has a scheme for.
#   --ios / --macos / --watch : single platform
#   --all                     : explicit "all available" (same as default)
#
# Uploads are serial with a 60s gap between each to avoid Apple's CDN
# rejecting concurrent uploads from the same API key.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

if [ -f .env ]; then
    set -a
    source .env
    set +a
else
    echo "❌ .env file not found. Copy .env.example to .env and fill in values."
    exit 1
fi

KEY_PATH="$APPSTORE_API_PRIVATE_KEY_PATH"
if [ ! -f "$KEY_PATH" ]; then
    echo "❌ API key not found at: $KEY_PATH"
    exit 1
fi

mkdir -p ~/.private_keys
KEY_FILENAME="AuthKey_${APPSTORE_API_KEY_ID}.p8"
if [ ! -f ~/.private_keys/"$KEY_FILENAME" ]; then
    ln -sf "$KEY_PATH" ~/.private_keys/"$KEY_FILENAME"
    echo "🔑 Symlinked API key to ~/.private_keys/"
fi

# App Store Connect rejects app icons with transparency. Check only: fixing the
# source images is left to whoever exports them. sips ships with macOS.
ICON_DIR="MortalLoom/App/Assets.xcassets/AppIcon.appiconset"
BAD_ICONS=false
for icon in "$ICON_DIR"/AppIcon-*.png; do
    ICON_ALPHA=$(sips -g hasAlpha "$icon" 2>&1 || true)
    case "$ICON_ALPHA" in
        *"hasAlpha: no"*)  ;;
        *"hasAlpha: yes"*) echo "❌ App icon has transparency: $icon"; BAD_ICONS=true ;;
        *)                 echo "❌ Could not read app icon: $icon"; BAD_ICONS=true ;;
    esac
done
if $BAD_ICONS; then
    echo "❌ App Store Connect rejects icons with transparency. Re-export the icons above as opaque PNGs."
    exit 1
fi

PROJECT="MortalLoom.xcodeproj"
BUILD_DIR="$SCRIPT_DIR/build"

# Scheme names
SCHEME_IOS="MortalLoom_iOS"
SCHEME_MACOS="MortalLoom_macOS"
SCHEME_WATCH="MortalLoom_watchOS"
SCHEME_TEST="MortalLoom_iOS"
TEST_BUNDLE="MortalLoomTests_iOS"
APP_NAME="MortalLoom"

AVAILABLE_SCHEMES=$(xcodebuild -project "$PROJECT" -list 2>/dev/null || true)
has_scheme() { echo "$AVAILABLE_SCHEMES" | grep -qxE "[[:space:]]*$1"; }

HAS_IOS=false;   has_scheme "$SCHEME_IOS"   && HAS_IOS=true
HAS_MACOS=false; has_scheme "$SCHEME_MACOS" && HAS_MACOS=true
HAS_WATCH=false; has_scheme "$SCHEME_WATCH" && HAS_WATCH=true

SKIP_TESTS=false
BUILD_IOS=false
BUILD_MACOS=false
BUILD_WATCH=false
EXPLICIT_IOS=false
EXPLICIT_MACOS=false
EXPLICIT_WATCH=false
FAN_OUT=false
for arg in "$@"; do
    case "$arg" in
        --skip-tests) SKIP_TESTS=true ;;
        --ios)   EXPLICIT_IOS=true ;;
        --macos) EXPLICIT_MACOS=true ;;
        --watch) EXPLICIT_WATCH=true ;;
        --all)   FAN_OUT=true ;;
    esac
done

if ! $EXPLICIT_IOS && ! $EXPLICIT_MACOS && ! $EXPLICIT_WATCH && ! $FAN_OUT; then
    FAN_OUT=true
fi
if $FAN_OUT; then
    $HAS_IOS   && BUILD_IOS=true
    $HAS_MACOS && BUILD_MACOS=true
    $HAS_WATCH && BUILD_WATCH=true
fi
if $EXPLICIT_IOS;   then $HAS_IOS   || { echo "❌ iOS scheme '$SCHEME_IOS' not found";     exit 1; }; BUILD_IOS=true;   fi
if $EXPLICIT_MACOS; then $HAS_MACOS || { echo "❌ macOS scheme '$SCHEME_MACOS' not found"; exit 1; }; BUILD_MACOS=true; fi
if $EXPLICIT_WATCH; then $HAS_WATCH || { echo "❌ watchOS scheme '$SCHEME_WATCH' not found"; exit 1; }; BUILD_WATCH=true; fi

if ! $BUILD_IOS && ! $BUILD_MACOS && ! $BUILD_WATCH; then
    echo "❌ No platforms to build."
    exit 1
fi

MSG="🎯 Deploying to:"
if $BUILD_IOS;   then MSG="$MSG iOS";     fi
if $BUILD_MACOS; then MSG="$MSG macOS";   fi
if $BUILD_WATCH; then MSG="$MSG watchOS"; fi
echo "$MSG"

# Auto-increment build # in project.yml + pbxproj with rollback on failure.
ORIG_PROJECT_YML=$(mktemp)
ORIG_PBXPROJ=$(mktemp)
cp project.yml "$ORIG_PROJECT_YML"
cp "$PROJECT/project.pbxproj" "$ORIG_PBXPROJ"

CURRENT_BUILD=$(grep -m1 'CURRENT_PROJECT_VERSION:' project.yml | awk '{print $2}')
NEW_BUILD=$((CURRENT_BUILD + 1))
echo "📦 Build number: $CURRENT_BUILD → $NEW_BUILD"
/usr/bin/sed -i '' "s/CURRENT_PROJECT_VERSION: ${CURRENT_BUILD}/CURRENT_PROJECT_VERSION: ${NEW_BUILD}/" project.yml

DEPLOY_SUCCESS=false
rollback_build_bump() {
    if [ "$DEPLOY_SUCCESS" = "false" ]; then
        # UPLOADED_ONE is defined later in the script, so default it here.
        if [ "${UPLOADED_ONE:-false}" = "true" ]; then
            # App Store Connect already has this build number; keep the bump so the next deploy uses a new one.
            echo "⚠️  Build $NEW_BUILD was already uploaded, so the build number bump is kept."
            echo "   Commit project.yml and $PROJECT/project.pbxproj before the next deploy."
        else
            echo "↩️  Rolling back build number bump (deploy did not complete)..."
            cp "$ORIG_PROJECT_YML" project.yml 2>/dev/null || true
            cp "$ORIG_PBXPROJ" "$PROJECT/project.pbxproj" 2>/dev/null || true
        fi
    fi
    rm -f "$ORIG_PROJECT_YML" "$ORIG_PBXPROJ"
}
trap rollback_build_bump EXIT

echo "⚙️  Regenerating Xcode project..."
xcodegen generate

if ! $SKIP_TESTS; then
    echo "🧪 Running tests..."
    DESTINATION=$(
        SIMINFO=$(xcrun simctl list devices available -j | python3 -c "
import json, sys
data = json.load(sys.stdin)
preferred = ['iPhone 17 Pro', 'iPhone 17', 'iPhone 16 Pro', 'iPhone 16', 'iPhone 15']
for name in preferred:
    for runtime, devices in data.get('devices', {}).items():
        if 'iOS' not in runtime:
            continue
        parts = runtime.replace('com.apple.CoreSimulator.SimRuntime.iOS-', '').split('-')
        os_ver = '.'.join(parts)
        for d in devices:
            if d.get('isAvailable') and d.get('name') == name:
                print(f'{name},{os_ver}'); sys.exit(0)
for runtime, devices in data.get('devices', {}).items():
    if 'iOS' not in runtime:
        continue
    parts = runtime.replace('com.apple.CoreSimulator.SimRuntime.iOS-', '').split('-')
    os_ver = '.'.join(parts)
    for d in devices:
        if d.get('isAvailable') and 'iPhone' in d.get('name', ''):
            print(f\"{d['name']},{os_ver}\"); sys.exit(0)
" 2>/dev/null)
        SIM_NAME="${SIMINFO%%,*}"
        SIM_OS="${SIMINFO##*,}"
        if [ -n "$SIM_NAME" ] && [ -n "$SIM_OS" ]; then
            echo "platform=iOS Simulator,name=$SIM_NAME,OS=$SIM_OS"
        else
            echo "platform=iOS Simulator,name=iPhone 16,OS=18.6"
        fi
    )
    echo "📱 Test destination: $DESTINATION"
    if ! xcodebuild test \
        -project "$PROJECT" \
        -scheme "$SCHEME_TEST" \
        -only-testing:"$TEST_BUNDLE" \
        -destination "$DESTINATION" \
        -configuration Debug \
        CODE_SIGNING_ALLOWED=NO \
        -quiet; then
        echo "❌ iOS unit tests failed — deployment stopped before archiving." >&2
        exit 1
    fi
    echo "✅ Tests complete"
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

EXPORT_PLIST="$BUILD_DIR/exportOptions.plist"
cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
</dict>
</plist>
EOF

# altool exits 0 even when uploads fail — grep for definitive banners only.
FAIL_MARKERS="UPLOAD FAILED|Validation failed \(|ERROR ITMS-|product-errors"

# altool note: what Xcode 14 deprecated was altool's Apple-ID / app-specific-password
# authentication (and altool for *notarization* — use `xcrun notarytool` there). The
# `--upload-app` App Store Connect delivery path used below, with API-key auth
# (--apiKey/--apiIssuer), remains supported — notarytool does NOT do App Store uploads.
# Apple is steering delivery toward Transporter / `xcodebuild -exportArchive`, so
# revisit before the next Xcode major. The FAIL_MARKERS grep above exists because
# altool's exit code is unreliable on failed uploads.

UPLOADED_ONE=false
inter_upload_delay() {
    if $UPLOADED_ONE; then
        echo "⏳ Waiting 60s before next upload to avoid Apple CDN contention..."
        sleep 60
    fi
}

# --- iOS ---
if $BUILD_IOS; then
    ARCHIVE_IOS="$BUILD_DIR/${APP_NAME}_iOS.xcarchive"
    EXPORT_IOS="$BUILD_DIR/export_ios"

    echo "📦 Archiving iOS..."
    # PROVISIONING: -allowProvisioningUpdates auto-manages signing for the CURRENT
    # capability set, but it canNOT create a profile for a newly-added entitlement
    # (App Groups, iCloud containers, HealthKit). After adding one, open the project
    # in Xcode → Signing & Capabilities and let it provision once, or this archive
    # fails with the misleading "Authentication failed: bearer token" (swift-gotchas
    # #9). Applies to the macOS/watchOS archive blocks below as well.
    xcodebuild archive \
        -project "$PROJECT" \
        -scheme "$SCHEME_IOS" \
        -configuration Release \
        -destination 'generic/platform=iOS' \
        -archivePath "$ARCHIVE_IOS" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$KEY_PATH" \
        -authenticationKeyID "$APPSTORE_API_KEY_ID" \
        -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
        -quiet
    echo "✅ iOS archive complete"

    echo "📤 Exporting iOS IPA..."
    xcodebuild -exportArchive \
        -archivePath "$ARCHIVE_IOS" \
        -exportOptionsPlist "$EXPORT_PLIST" \
        -exportPath "$EXPORT_IOS" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$KEY_PATH" \
        -authenticationKeyID "$APPSTORE_API_KEY_ID" \
        -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
        -quiet

    IPA_PATH=$(find "$EXPORT_IOS" -name "*.ipa" | head -1)
    if [ -z "$IPA_PATH" ]; then
        echo "❌ iOS IPA not found in $EXPORT_IOS"
        ls -la "$EXPORT_IOS/"
        exit 1
    fi

    inter_upload_delay
    echo "🚀 Uploading iOS to TestFlight..."
    IOS_UPLOAD_LOG="$BUILD_DIR/ios_upload.log"
    set +e
    xcrun altool --upload-app \
        --file "$IPA_PATH" \
        --type ios \
        --apiKey "$APPSTORE_API_KEY_ID" \
        --apiIssuer "$APPSTORE_ISSUER_ID" \
        --transport DAV 2>&1 | tee "$IOS_UPLOAD_LOG"
    IOS_UPLOAD_STATUS=${PIPESTATUS[0]}
    set -e
    if [ "$IOS_UPLOAD_STATUS" -ne 0 ] || grep -qE "$FAIL_MARKERS" "$IOS_UPLOAD_LOG"; then
        echo "❌ iOS upload failed — see errors above"
        exit 1
    fi
    echo "✅ iOS upload complete!"
    UPLOADED_ONE=true
fi

# --- macOS ---
if $BUILD_MACOS; then
    ARCHIVE_MACOS="$BUILD_DIR/${APP_NAME}_macOS.xcarchive"
    EXPORT_MACOS="$BUILD_DIR/export_macos"

    echo "📦 Archiving macOS..."
    xcodebuild archive \
        -project "$PROJECT" \
        -scheme "$SCHEME_MACOS" \
        -configuration Release \
        -destination 'generic/platform=macOS' \
        -archivePath "$ARCHIVE_MACOS" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$KEY_PATH" \
        -authenticationKeyID "$APPSTORE_API_KEY_ID" \
        -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
        -quiet
    echo "✅ macOS archive complete"

    echo "📤 Exporting macOS pkg..."
    xcodebuild -exportArchive \
        -archivePath "$ARCHIVE_MACOS" \
        -exportOptionsPlist "$EXPORT_PLIST" \
        -exportPath "$EXPORT_MACOS" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$KEY_PATH" \
        -authenticationKeyID "$APPSTORE_API_KEY_ID" \
        -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
        -quiet

    PKG_PATH=$(find "$EXPORT_MACOS" -name "*.pkg" | head -1)
    if [ -z "$PKG_PATH" ]; then
        echo "❌ macOS package not found in $EXPORT_MACOS"
        ls -la "$EXPORT_MACOS/"
        exit 1
    fi

    inter_upload_delay
    echo "🚀 Uploading macOS to TestFlight..."
    MACOS_UPLOAD_LOG="$BUILD_DIR/macos_upload.log"
    set +e
    # NB: Apple's altool accepts --type macos (preferred) — the old --type osx
    # still works but we standardize on the current name.
    xcrun altool --upload-app \
        --file "$PKG_PATH" \
        --type macos \
        --apiKey "$APPSTORE_API_KEY_ID" \
        --apiIssuer "$APPSTORE_ISSUER_ID" \
        --transport DAV 2>&1 | tee "$MACOS_UPLOAD_LOG"
    MACOS_UPLOAD_STATUS=${PIPESTATUS[0]}
    set -e
    if [ "$MACOS_UPLOAD_STATUS" -ne 0 ] || grep -qE "$FAIL_MARKERS" "$MACOS_UPLOAD_LOG"; then
        echo "❌ macOS upload failed — see errors above"
        exit 1
    fi
    echo "✅ macOS upload complete!"
    UPLOADED_ONE=true
fi

# --- watchOS (standalone) ---
if $BUILD_WATCH; then
    ARCHIVE_WATCH="$BUILD_DIR/${APP_NAME}_watchOS.xcarchive"
    EXPORT_WATCH="$BUILD_DIR/export_watchos"

    echo "📦 Archiving watchOS..."
    xcodebuild archive \
        -project "$PROJECT" \
        -scheme "$SCHEME_WATCH" \
        -configuration Release \
        -destination 'generic/platform=watchOS' \
        -archivePath "$ARCHIVE_WATCH" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$KEY_PATH" \
        -authenticationKeyID "$APPSTORE_API_KEY_ID" \
        -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
        -quiet
    echo "✅ watchOS archive complete"

    echo "📤 Exporting watchOS IPA..."
    xcodebuild -exportArchive \
        -archivePath "$ARCHIVE_WATCH" \
        -exportOptionsPlist "$EXPORT_PLIST" \
        -exportPath "$EXPORT_WATCH" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$KEY_PATH" \
        -authenticationKeyID "$APPSTORE_API_KEY_ID" \
        -authenticationKeyIssuerID "$APPSTORE_ISSUER_ID" \
        -quiet

    WATCH_IPA=$(find "$EXPORT_WATCH" -name "*.ipa" | head -1)
    if [ -z "$WATCH_IPA" ]; then
        echo "❌ watchOS IPA not found in $EXPORT_WATCH"
        ls -la "$EXPORT_WATCH/"
        exit 1
    fi

    inter_upload_delay
    echo "🚀 Uploading watchOS to TestFlight..."
    WATCH_UPLOAD_LOG="$BUILD_DIR/watch_upload.log"
    set +e
    xcrun altool --upload-app \
        --file "$WATCH_IPA" \
        --type ios \
        --apiKey "$APPSTORE_API_KEY_ID" \
        --apiIssuer "$APPSTORE_ISSUER_ID" \
        --transport DAV 2>&1 | tee "$WATCH_UPLOAD_LOG"
    WATCH_UPLOAD_STATUS=${PIPESTATUS[0]}
    set -e
    if [ "$WATCH_UPLOAD_STATUS" -ne 0 ] || grep -qE "$FAIL_MARKERS" "$WATCH_UPLOAD_LOG"; then
        echo "❌ watchOS upload failed — see errors above"
        exit 1
    fi
    echo "✅ watchOS upload complete!"
    UPLOADED_ONE=true
fi

echo "✅ Build $NEW_BUILD submitted to TestFlight."
echo "🔗 https://appstoreconnect.apple.com/apps/6760883701/testflight"

# Commit + push the build-number bump (MortalLoom's historical convention).
git add project.yml "$PROJECT/project.pbxproj"
git commit -m "build: bump to $NEW_BUILD"
DEPLOY_SUCCESS=true
echo "📝 Committed build number bump"
git pull --rebase --autostash && git push
echo "📤 Pushed to remote"

rm -rf "$BUILD_DIR"
echo "🧹 Cleaned build artifacts"
