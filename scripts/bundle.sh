#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="check-yo-self"
APP_BUNDLE="${ROOT_DIR}/build/${APP_NAME}.app"
INSTALL_PATH="/Applications/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"

INSTALL=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
    esac
done

cd "${ROOT_DIR}"

echo "Building ${APP_NAME} (arm64 release)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -x "${BIN_PATH}" ]]; then
    echo "Error: compiled binary not found at ${BIN_PATH}" >&2
    exit 1
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

cat > "${CONTENTS}/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>check-yo-self</string>
    <key>CFBundleIdentifier</key>
    <string>com.checkyoself.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Check Yo Self</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.0</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>Check Yo Self uses your MacBook camera briefly and locally on the Apple Neural Engine to notice when you lean too close or slouch. No images are ever saved or sent anywhere.</string>
    <key>NSMotionUsageDescription</key>
    <string>Check Yo Self optionally reads AirPods head-tilt motion for camera-free posture reminders.</string>
</dict>
</plist>
EOF

# Pick the most stable code-signing identity available so macOS TCC Camera permission
# stays bound to a persistent certificate requirement instead of a volatile ad-hoc cdhash:
# 1. Explicit CHECKYOSELF_SIGN_IDENTITY env var
# 2. Local persistent cert "CheckYoSelf Local Signing" (from ./scripts/setup-signing.sh)
# 3. Any installed Developer ID Application or Apple Development identity
# 4. Ad-hoc fallback ("-")
SIGN_ID="${CHECKYOSELF_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_ID}" ]]; then
    if security find-identity -p codesigning "${HOME}/Library/Keychains/login.keychain-db" 2>/dev/null | grep -q "CheckYoSelf Local Signing"; then
        SIGN_ID="CheckYoSelf Local Signing"
    else
        SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}' || true)"
    fi
fi

if [[ -n "${SIGN_ID}" ]]; then
    echo "Signing with persistent identity: ${SIGN_ID}"
    codesign --force --deep --sign "${SIGN_ID}" --identifier com.checkyoself.app "${APP_BUNDLE}"
else
    echo "Signing ad-hoc (run ./scripts/setup-signing.sh once for persistent signing across rebuilds)"
    codesign --force --deep --sign - --identifier com.checkyoself.app "${APP_BUNDLE}"
fi

echo "Designated requirement:"
codesign -d -r- "${APP_BUNDLE}" 2>&1 | grep -E "designated =>|Authority=" || true

if [[ "${INSTALL}" -eq 1 ]]; then
    pkill -x "${APP_NAME}" 2>/dev/null || true
    sleep 0.4
    rm -rf "${INSTALL_PATH}"
    ditto "${APP_BUNDLE}" "${INSTALL_PATH}"
    echo "Installed: ${INSTALL_PATH}"
    echo "Launch with: open \"${INSTALL_PATH}\""
else
    echo "Built bundle: ${APP_BUNDLE}"
    echo "Install with: ./scripts/bundle.sh --install"
fi
