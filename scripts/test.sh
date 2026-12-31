#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
PLUGIN_DIR="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [[ "${DEV_DIR}" == "/Library/Developer/CommandLineTools" && -d "${PLUGIN_DIR}" ]]; then
    exec swift test -Xswiftc -plugin-path -Xswiftc "${PLUGIN_DIR}" "$@"
else
    exec swift test "$@"
fi
