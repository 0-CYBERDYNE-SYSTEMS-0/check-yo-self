#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="check-yo-self"
INSTALL_PATH="/Applications/${APP_NAME}.app"
ARTIFACTS_DIR="${ROOT_DIR}/build/release-artifacts"
ARCHIVE_PATH=""

usage() {
    cat <<'EOF'
Usage: ./scripts/install-direct.sh [ARCHIVE_PATH]

Installs check-yo-self.app from a local .dmg or .zip archive (defaulting to
build/release-artifacts/check-yo-self-0.4.0-arm64.dmg or .zip), verifying its
code signature before atomically swapping /Applications/check-yo-self.app.
EOF
}

for arg in "$@"; do
    case "${arg}" in
        -h|--help) usage; exit 0 ;;
        -*) echo "Error: unknown flag '${arg}'." >&2; usage >&2; exit 1 ;;
        *)
            if [[ -n "${ARCHIVE_PATH}" ]]; then
                echo "Error: expected at most one archive path." >&2
                exit 1
            fi
            ARCHIVE_PATH="${arg}"
            ;;
    esac
done

if [[ -z "${ARCHIVE_PATH}" ]]; then
    if [[ -f "${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.dmg" ]]; then
        ARCHIVE_PATH="${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.dmg"
    elif [[ -f "${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.zip" ]]; then
        ARCHIVE_PATH="${ARTIFACTS_DIR}/${APP_NAME}-0.4.0-arm64.zip"
    else
        echo "Error: no archive specified and no default 0.4.0 .dmg/.zip found in ${ARTIFACTS_DIR}." >&2
        exit 1
    fi
fi

if [[ ! -f "${ARCHIVE_PATH}" ]]; then
    echo "Error: archive not found at ${ARCHIVE_PATH}" >&2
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
codesign --verify --strict --verbose=2 "${STAGE_PATH}"

if [[ -d "${INSTALL_PATH}" ]]; then
    mv "${INSTALL_PATH}" "${PREV_PATH}"
    SWAPPED=1
fi
mv "${STAGE_PATH}" "${INSTALL_PATH}"
SWAPPED=0
rm -rf "${PREV_PATH}"

echo "Installed atomically: ${INSTALL_PATH}"
open "${INSTALL_PATH}"
