#!/usr/bin/env bash
set -euo pipefail

APP_NAME="check-yo-self"
REPO="0-CYBERDYNE-SYSTEMS-0/check-yo-self"
INSTALL_PATH="/Applications/${APP_NAME}.app"
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
ROOT_DIR="${SCRIPT_DIR:+$(cd "${SCRIPT_DIR}/.." && pwd)}"
ARTIFACTS_DIR="${ROOT_DIR:+${ROOT_DIR}/build/release-artifacts}"

ARCHIVE_PATH=""
FROM_GITHUB=0
RELEASE_TAG="latest"
KEEP_QUARANTINE=0
NO_LAUNCH=0

usage() {
    cat <<'EOF'
Usage: ./scripts/install-direct.sh [options] [ARCHIVE_PATH]

Installs check-yo-self.app from a local .dmg/.zip archive or directly from
GitHub Releases, verifies SHA-256 (for GitHub downloads) and code signature,
atomically swaps /Applications/check-yo-self.app, and launches the app.

Options:
  --from-github [tag]  Download release archive + SHA256SUMS.txt from GitHub
                       (default tag: latest; auto-selected when piped via curl)
  --keep-quarantine    Do not clear com.apple.quarantine after verification
  --no-launch          Install without launching the app
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --from-github)
            FROM_GITHUB=1
            if [[ $# -ge 2 && "$2" != -* ]]; then
                RELEASE_TAG="$2"
                shift 2
            else
                shift
            fi
            ;;
        --keep-quarantine) KEEP_QUARANTINE=1; shift ;;
        --no-launch) NO_LAUNCH=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Error: unknown flag '$1'." >&2; usage >&2; exit 1 ;;
        *)
            if [[ -n "${ARCHIVE_PATH}" ]]; then
                echo "Error: expected at most one archive path." >&2
                exit 1
            fi
            ARCHIVE_PATH="$1"
            shift
            ;;
    esac
done

if [[ "$(uname -m)" != "arm64" ]]; then
    echo "Error: Check Yo Self requires Apple Silicon (arm64); detected $(uname -m)." >&2
    exit 1
fi

WORK_DIR="$(mktemp -d)"
MOUNT_DIR=""
STAGE_PATH="/Applications/.${APP_NAME}.app.staging.$$"
PREV_PATH="/Applications/.${APP_NAME}.app.prev.$$"
SWAPPED=0

cleanup() {
    local rc=$?
    if [[ -n "${MOUNT_DIR}" ]]; then
        hdiutil detach "${MOUNT_DIR}" -quiet >/dev/null 2>&1 || true
    fi
    if [[ "${rc}" -ne 0 && "${SWAPPED}" -eq 1 && -d "${PREV_PATH}" && ! -d "${INSTALL_PATH}" ]]; then
        mv "${PREV_PATH}" "${INSTALL_PATH}" || true
    fi
    rm -rf "${STAGE_PATH}" "${WORK_DIR}"
    if [[ "${rc}" -eq 0 ]]; then
        rm -rf "${PREV_PATH}"
    fi
}
trap cleanup EXIT

if [[ -z "${ARCHIVE_PATH}" && "${FROM_GITHUB}" -eq 0 ]]; then
    if [[ -n "${ARTIFACTS_DIR}" && -f "${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.dmg" ]]; then
        ARCHIVE_PATH="${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.dmg"
    elif [[ -n "${ARTIFACTS_DIR}" && -f "${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.zip" ]]; then
        ARCHIVE_PATH="${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.zip"
    else
        FROM_GITHUB=1
    fi
fi

if [[ "${FROM_GITHUB}" -eq 1 ]]; then
    if [[ "${RELEASE_TAG}" == "latest" ]]; then
        BASE_URL="https://github.com/${REPO}/releases/latest/download"
    else
        BASE_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}"
    fi

    SUMS_FILE="${WORK_DIR}/SHA256SUMS.txt"
    echo "Fetching checksums from ${BASE_URL}/SHA256SUMS.txt..."
    curl -fsSL "${BASE_URL}/SHA256SUMS.txt" -o "${SUMS_FILE}"

    ZIP_NAME="$(awk '/-arm64\.zip$/ {print $2; exit}' "${SUMS_FILE}")"
    if [[ -z "${ZIP_NAME}" ]]; then
        echo "Error: could not find an arm64 .zip entry in SHA256SUMS.txt." >&2
        exit 1
    fi
    EXPECTED_SHA="$(awk -v name="${ZIP_NAME}" '$2 == name {print $1; exit}' "${SUMS_FILE}")"

    ARCHIVE_PATH="${WORK_DIR}/${ZIP_NAME}"
    echo "Downloading ${ZIP_NAME}..."
    curl -fsSL "${BASE_URL}/${ZIP_NAME}" -o "${ARCHIVE_PATH}"

    ACTUAL_SHA="$(shasum -a 256 "${ARCHIVE_PATH}" | awk '{print $1}')"
    if [[ "${ACTUAL_SHA}" != "${EXPECTED_SHA}" ]]; then
        echo "Error: SHA-256 mismatch for ${ZIP_NAME} (expected ${EXPECTED_SHA}, got ${ACTUAL_SHA})." >&2
        exit 1
    fi
    echo "Verified SHA-256: ${ACTUAL_SHA}"
fi

if [[ ! -f "${ARCHIVE_PATH}" ]]; then
    echo "Error: archive not found at ${ARCHIVE_PATH}" >&2
    exit 1
fi

case "${ARCHIVE_PATH}" in
    *.dmg|*.DMG)
        MOUNT_DIR="${WORK_DIR}/mnt"
        mkdir -p "${MOUNT_DIR}"
        hdiutil attach "${ARCHIVE_PATH}" -nobrowse -readonly -mountpoint "${MOUNT_DIR}" >/dev/null
        SRC_APP="${MOUNT_DIR}/${APP_NAME}.app"
        ;;
    *.zip|*.ZIP)
        EXTRACT_DIR="${WORK_DIR}/extract"
        mkdir -p "${EXTRACT_DIR}"
        ditto -x -k "${ARCHIVE_PATH}" "${EXTRACT_DIR}"
        SRC_APP="${EXTRACT_DIR}/${APP_NAME}.app"
        ;;
    *)
        echo "Error: unsupported archive format (expected .dmg or .zip): ${ARCHIVE_PATH}" >&2
        exit 1
        ;;
esac

if [[ ! -d "${SRC_APP}" ]]; then
    echo "Error: ${APP_NAME}.app not found inside ${ARCHIVE_PATH}" >&2
    exit 1
fi

echo "Verifying code signature on ${SRC_APP}..."
codesign --verify --strict --verbose=2 "${SRC_APP}"

if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    pkill -TERM -x "${APP_NAME}" 2>/dev/null || true
    for _ in $(seq 1 15); do
        if ! pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done
    if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
        pkill -KILL -x "${APP_NAME}" 2>/dev/null || true
        sleep 0.1
    fi
fi

ditto "${SRC_APP}" "${STAGE_PATH}"
if [[ "${KEEP_QUARANTINE}" -eq 0 ]]; then
    # Direct GitHub downloads are ad-hoc signed (not notarized); clear quarantine only
    # after SHA-256 and strict codesign verification succeed so macOS allows launch.
    xattr -dr com.apple.quarantine "${STAGE_PATH}" 2>/dev/null || true
fi
codesign --verify --strict --verbose=2 "${STAGE_PATH}"

if [[ -d "${INSTALL_PATH}" ]]; then
    mv "${INSTALL_PATH}" "${PREV_PATH}"
    SWAPPED=1
fi
mv "${STAGE_PATH}" "${INSTALL_PATH}"
SWAPPED=0
rm -rf "${PREV_PATH}"

echo "Installed atomically: ${INSTALL_PATH}"
if [[ "${NO_LAUNCH}" -eq 0 ]]; then
    open "${INSTALL_PATH}"
fi
