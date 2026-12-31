#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="check-yo-self"
BUNDLE_ID="com.checkyoself.app"
APP_BUNDLE="${ROOT_DIR}/build/${APP_NAME}.app"
ARTIFACTS_DIR="${ROOT_DIR}/build/release-artifacts"
DSYM_PATH="${ARTIFACTS_DIR}/${APP_NAME}.app.dSYM"
MANIFEST_PATH="${ARTIFACTS_DIR}/build-manifest.json"
ENTITLEMENTS_PATH="${ROOT_DIR}/packaging/CheckYoSelf.entitlements"
ICON_SRC="${ROOT_DIR}/packaging/AppIcon.icns"
INSTALL_PATH="/Applications/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RESOURCES_DIR="${CONTENTS}/Resources"

VERSION="0.4.0"
BUILD_NUM="4"
ALLOW_DIRTY=0
ALLOW_ADHOC=0
INSTALL=0

usage() {
    cat <<'EOF'
Usage: ./scripts/bundle.sh [options]

Options:
  --version <v>     CFBundleShortVersionString (default: 0.4.0)
  --build <n>       CFBundleVersion integer (default: 4)
  --allow-dirty     Permit building from a dirty git worktree
  --allow-adhoc     Permit ad-hoc signing when no persistent identity exists
  --install         Atomically install into /Applications/check-yo-self.app
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 && -n "$2" ]] || { echo "Error: --version requires a value." >&2; exit 1; }
            VERSION="$2"
            shift 2
            ;;
        --build)
            [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]] || { echo "Error: --build requires a numeric value." >&2; exit 1; }
            BUILD_NUM="$2"
            shift 2
            ;;
        --allow-dirty) ALLOW_DIRTY=1; shift ;;
        --allow-adhoc) ALLOW_ADHOC=1; shift ;;
        --install) INSTALL=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Error: unknown flag '$1'." >&2; usage >&2; exit 1 ;;
    esac
done

cd "${ROOT_DIR}"

if [[ ! -f "${ENTITLEMENTS_PATH}" ]]; then
    echo "Error: missing entitlements file at ${ENTITLEMENTS_PATH}" >&2
    exit 1
fi

GIT_SHA="$(git rev-parse HEAD)"
PORCELAIN="$(git status --porcelain)"
DIRTY=false
if [[ -n "${PORCELAIN}" ]]; then
    DIRTY=true
    if [[ "${ALLOW_DIRTY}" -ne 1 ]]; then
        echo "Error: git worktree is dirty. Commit or stash changes, or pass --allow-dirty for local dev builds." >&2
        exit 1
    fi
    echo "Warning: building from a dirty git worktree (--allow-dirty)." >&2
fi

if [[ ! -f "${ICON_SRC}" ]]; then
    echo "Generating app icon at ${ICON_SRC}..."
    swift "${ROOT_DIR}/scripts/generate-icon.swift" "${ICON_SRC}"
fi

echo "Building ${APP_NAME} v${VERSION} (${BUILD_NUM}, arm64 release)..."
swift build -c release --arch arm64

BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"
if [[ ! -x "${BIN_PATH}" ]]; then
    echo "Error: compiled binary not found at ${BIN_PATH}" >&2
    exit 1
fi

ARCH_INFO="$(lipo -info "${BIN_PATH}")"
if [[ "${ARCH_INFO}" != *"Non-fat file"* || "${ARCH_INFO}" != *"architecture: arm64"* ]]; then
    echo "Error: expected thin arm64 binary, got: ${ARCH_INFO}" >&2
    exit 1
fi

rm -rf "${APP_BUNDLE}" "${DSYM_PATH}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}" "${ARTIFACTS_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "${ICON_SRC}" "${RESOURCES_DIR}/AppIcon.icns"

cat > "${CONTENTS}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Check Yo Self</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.healthcare-fitness</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 check-yo-self contributors. MIT License.</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>Check Yo Self processes frames locally from your MacBook camera using brief pulsed checks (plus optional sustained streaming in Live Meter or Continuous mode) to detect when you lean too close or slouch. No images are ever saved and there is zero network egress.</string>
</dict>
</plist>
EOF

plutil -lint "${CONTENTS}/Info.plist" >/dev/null

# Generate .dSYM before codesigning so Mach-O LC_UUID matches the signed executable.
dsymutil "${MACOS_DIR}/${APP_NAME}" -o "${DSYM_PATH}"

# Identity preference:
# 1. Explicit CHECKYOSELF_SIGN_IDENTITY env var
# 2. Valid "CheckYoSelf Local Signing" identity
# 3. First valid Developer ID Application or Apple Development identity
# 4. Fail unless --allow-adhoc is passed
VALID_IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
SIGN_ID="${CHECKYOSELF_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_ID}" ]]; then
    if printf '%s\n' "${VALID_IDS}" | grep -q '"CheckYoSelf Local Signing"'; then
        SIGN_ID="CheckYoSelf Local Signing"
    else
        SIGN_ID="$(printf '%s\n' "${VALID_IDS}" | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}' || true)"
    fi
fi

ADHOC=false
SIGN_ARGS=(--force --options runtime --entitlements "${ENTITLEMENTS_PATH}" --identifier "${BUNDLE_ID}")
if [[ -n "${SIGN_ID}" ]]; then
    echo "Signing with persistent identity: ${SIGN_ID}"
    if [[ "${SIGN_ID}" == *"Developer ID Application"* ]]; then
        SIGN_ARGS+=(--timestamp)
    fi
    codesign "${SIGN_ARGS[@]}" --sign "${SIGN_ID}" "${APP_BUNDLE}"
    MANIFEST_SIGN_ID="${SIGN_ID}"
else
    if [[ "${ALLOW_ADHOC}" -ne 1 ]]; then
        echo "Error: no valid persistent code-signing identity found." >&2
        echo "Run ./scripts/setup-signing.sh once, set CHECKYOSELF_SIGN_IDENTITY, or pass --allow-adhoc for CI/dev." >&2
        exit 1
    fi
    ADHOC=true
    MANIFEST_SIGN_ID="adhoc"
    echo "WARNING: signing AD-HOC (--allow-adhoc). Camera TCC and Launch at Login may reset on rebuild!" >&2
    codesign "${SIGN_ARGS[@]}" --sign - "${APP_BUNDLE}"
fi

codesign --verify --strict --verbose=2 "${APP_BUNDLE}"

CS_DETAILS="$(codesign -dvvv "${APP_BUNDLE}" 2>&1)"
if ! printf '%s\n' "${CS_DETAILS}" | grep -qE 'flags=.*\(.*runtime.*\)'; then
    echo "Error: Hardened Runtime flag missing on signed bundle." >&2
    exit 1
fi

ENT_OUT="$(codesign -d --entitlements - --xml "${APP_BUNDLE}" 2>/dev/null)"
python3 -c '
import plistlib, sys
data = plistlib.loads(sys.stdin.buffer.read())
expected = {"com.apple.security.device.camera": True}
if data != expected:
    sys.stderr.write(f"Error: unexpected entitlements: {data!r} (expected {expected!r})\n")
    sys.exit(1)
' <<< "${ENT_OUT}"

echo "Designated requirement:"
codesign -d -r- "${APP_BUNDLE}" 2>&1 | grep -E "designated =>|Authority=" || true

BIN_UUID="$(dwarfdump --uuid "${MACOS_DIR}/${APP_NAME}" | awk '/arm64/ {print $2; exit}')"
DSYM_UUID="$(dwarfdump --uuid "${DSYM_PATH}" | awk '/arm64/ {print $2; exit}')"
if [[ -z "${BIN_UUID}" || "${BIN_UUID}" != "${DSYM_UUID}" ]]; then
    echo "Error: binary UUID (${BIN_UUID}) does not match dSYM UUID (${DSYM_UUID})." >&2
    exit 1
fi

SIGNED_SHA="$(shasum -a 256 "${MACOS_DIR}/${APP_NAME}" | awk '{print $1}')"
SWIFT_VER="$(swift --version | head -n 1)"
MACOS_VER="$(sw_vers -productVersion) ($(sw_vers -buildVersion))"
BUILT_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

python3 - "${MANIFEST_PATH}" "${VERSION}" "${BUILD_NUM}" "${GIT_SHA}" "${DIRTY}" "${ADHOC}" "${MANIFEST_SIGN_ID}" "${BIN_UUID}" "${DSYM_UUID}" "${SIGNED_SHA}" "${SWIFT_VER}" "${MACOS_VER}" "${BUILT_AT}" <<'PY'
import json, sys
(
    path, version, build, git_sha, dirty, adhoc, sign_id,
    bin_uuid, dsym_uuid, signed_sha, swift_ver, macos_ver, built_at
) = sys.argv[1:]
manifest = {
    "version": version,
    "build": int(build),
    "gitSha": git_sha,
    "dirty": dirty == "true",
    "adhoc": adhoc == "true",
    "signIdentity": sign_id,
    "arch": "arm64",
    "binaryUuid": bin_uuid,
    "dsymUuid": dsym_uuid,
    "signedBinarySha256": signed_sha,
    "swiftVersion": swift_ver,
    "macOSVersion": macos_ver,
    "builtAt": built_at,
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY
echo "Wrote manifest: ${MANIFEST_PATH}"

stop_running_app() {
    if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
        pkill -TERM -x "${APP_NAME}" 2>/dev/null || true
        for _ in $(seq 1 15); do
            if ! pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
                return 0
            fi
            sleep 0.1
        done
        pkill -KILL -x "${APP_NAME}" 2>/dev/null || true
        sleep 0.1
    fi
}

if [[ "${INSTALL}" -eq 1 ]]; then
    STAGE_PATH="/Applications/.${APP_NAME}.app.staging.$$"
    PREV_PATH="/Applications/.${APP_NAME}.app.prev.$$"
    SWAPPED=0
    cleanup_install() {
        local rc=$?
        if [[ "${rc}" -ne 0 && "${SWAPPED}" -eq 1 && -d "${PREV_PATH}" && ! -d "${INSTALL_PATH}" ]]; then
            mv "${PREV_PATH}" "${INSTALL_PATH}" || true
        fi
        rm -rf "${STAGE_PATH}"
        if [[ "${rc}" -eq 0 ]]; then
            rm -rf "${PREV_PATH}"
        fi
    }
    trap cleanup_install EXIT

    stop_running_app
    ditto "${APP_BUNDLE}" "${STAGE_PATH}"
    codesign --verify --strict --verbose=2 "${STAGE_PATH}"

    if [[ -d "${INSTALL_PATH}" ]]; then
        mv "${INSTALL_PATH}" "${PREV_PATH}"
        SWAPPED=1
    fi
    mv "${STAGE_PATH}" "${INSTALL_PATH}"
    SWAPPED=0
    rm -rf "${PREV_PATH}"
    trap - EXIT

    echo "Installed atomically: ${INSTALL_PATH}"
    echo "Launch with: open \"${INSTALL_PATH}\""
else
    echo "Built bundle: ${APP_BUNDLE}"
    echo "Install with: ./scripts/bundle.sh --install"
fi
