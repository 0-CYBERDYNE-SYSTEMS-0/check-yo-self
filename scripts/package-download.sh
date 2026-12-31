#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="check-yo-self"
VERSION="0.4.0"
BUNDLE_PATH="${ROOT_DIR}/build/${APP_NAME}.app"
ARTIFACTS_DIR="${ROOT_DIR}/build/release-artifacts"

usage() {
    cat <<'EOF'
Usage: ./scripts/package-download.sh [options]

Packages a verified check-yo-self.app into downloadable .zip and .dmg archives
with SHA256SUMS.txt under build/release-artifacts/.

Options:
  --version <v>     Version label for output archive names (default: 0.4.0)
  --bundle <path>   Path to signed .app bundle (default: build/check-yo-self.app)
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
        --bundle)
            [[ $# -ge 2 && -n "$2" ]] || { echo "Error: --bundle requires a path." >&2; exit 1; }
            BUNDLE_PATH="$2"
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Error: unknown flag '$1'." >&2; usage >&2; exit 1 ;;
    esac
done

if [[ ! -d "${BUNDLE_PATH}" ]]; then
    echo "Error: bundle not found at ${BUNDLE_PATH}" >&2
    exit 1
fi

codesign --verify --strict --verbose=2 "${BUNDLE_PATH}"
mkdir -p "${ARTIFACTS_DIR}"

ZIP_NAME="${APP_NAME}-${VERSION}-arm64.zip"
DMG_NAME="${APP_NAME}-${VERSION}-arm64.dmg"
ZIP_PATH="${ARTIFACTS_DIR}/${ZIP_NAME}"
DMG_PATH="${ARTIFACTS_DIR}/${DMG_NAME}"
SUMS_PATH="${ARTIFACTS_DIR}/SHA256SUMS.txt"

rm -f "${ZIP_PATH}" "${DMG_PATH}" "${SUMS_PATH}"

echo "Creating ${ZIP_PATH}..."
ditto -c -k --sequesterRsrc --keepParent "${BUNDLE_PATH}" "${ZIP_PATH}"

DMG_STAGE="$(mktemp -d)"
trap 'rm -rf "${DMG_STAGE}"' EXIT
ditto "${BUNDLE_PATH}" "${DMG_STAGE}/${APP_NAME}.app"
ln -s /Applications "${DMG_STAGE}/Applications"

echo "Creating ${DMG_PATH}..."
DMG_CREATED=0
for attempt in 1 2 3; do
    if hdiutil create \
        -volname "Check Yo Self ${VERSION}" \
        -srcfolder "${DMG_STAGE}" \
        -ov \
        -format UDZO \
        "${DMG_PATH}" >/dev/null; then
        DMG_CREATED=1
        break
    fi
    echo "hdiutil create attempt ${attempt} failed; retrying..." >&2
    rm -f "${DMG_PATH}"
    sleep 2
done
if [[ "${DMG_CREATED}" -ne 1 ]]; then
    echo "Error: hdiutil create failed after 3 attempts." >&2
    exit 1
fi

echo "Validating archives..."
unzip -t "${ZIP_PATH}" >/dev/null
hdiutil verify "${DMG_PATH}" >/dev/null

(
    cd "${ARTIFACTS_DIR}"
    shasum -a 256 "${ZIP_NAME}" "${DMG_NAME}" > SHA256SUMS.txt
)

echo "Packaged:"
cat "${SUMS_PATH}"
