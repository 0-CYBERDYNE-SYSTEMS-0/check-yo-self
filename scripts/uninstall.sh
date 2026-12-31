#!/usr/bin/env bash
set -euo pipefail

APP_NAME="check-yo-self"
BUNDLE_ID="com.checkyoself.app"
INSTALL_PATH="/Applications/${APP_NAME}.app"
EXEC_PATH="${INSTALL_PATH}/Contents/MacOS/${APP_NAME}"
CACHE_DIR="${HOME}/Library/Caches/${BUNDLE_ID}"
SUPPORT_DIR="${HOME}/Library/Application Support/${APP_NAME}"
REMOVE_DEFAULTS=0

usage() {
    cat <<'EOF'
Usage: ./scripts/uninstall.sh [--remove-defaults]

Stops check-yo-self, unregisters its Launch at Login item, removes the app
bundle and local cache/support directories. Never touches TooClose.app or
com.tooclose.app.

Options:
  --remove-defaults   Also delete the com.checkyoself.app UserDefaults domain
  -h, --help          Show this help message
EOF
}

for arg in "$@"; do
    case "${arg}" in
        --remove-defaults) REMOVE_DEFAULTS=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Error: unknown flag '${arg}'." >&2; usage >&2; exit 1 ;;
    esac
done

if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    echo "Stopping ${APP_NAME}..."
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

if [[ -x "${EXEC_PATH}" ]]; then
    echo "Unregistering Launch at Login item (if registered)..."
    if ! "${EXEC_PATH}" --unregister-login-item; then
        echo "Warning: --unregister-login-item returned non-zero; verify Login Items in System Settings if enabled." >&2
    fi
fi

for target in "${INSTALL_PATH}" "${CACHE_DIR}" "${SUPPORT_DIR}"; do
    if [[ -e "${target}" ]]; then
        rm -rf "${target}"
        echo "Removed: ${target}"
    fi
done

if [[ "${REMOVE_DEFAULTS}" -eq 1 ]]; then
    if defaults read "${BUNDLE_ID}" >/dev/null 2>&1; then
        defaults delete "${BUNDLE_ID}"
        echo "Deleted defaults domain: ${BUNDLE_ID}"
    else
        echo "No defaults domain found for ${BUNDLE_ID}."
    fi
else
    echo "Preserved defaults domain ${BUNDLE_ID} (pass --remove-defaults to delete)."
fi

echo "Uninstall complete. Legacy /Applications/TooClose.app and com.tooclose.app (if present) were left untouched."
