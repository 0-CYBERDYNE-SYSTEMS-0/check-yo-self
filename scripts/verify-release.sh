#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="check-yo-self"
BUNDLE_PATH="${ROOT_DIR}/build/${APP_NAME}.app"
CI_MODE=0
ALLOW_ADHOC=0

usage() {
    cat <<'EOF'
Usage: ./scripts/verify-release.sh [options]

Options:
  --ci              CI verification mode (permits ad-hoc signature)
  --allow-adhoc     Permit ad-hoc signature for local testing
  --bundle <path>   Path to .app bundle (default: build/check-yo-self.app)
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ci) CI_MODE=1; shift ;;
        --allow-adhoc) ALLOW_ADHOC=1; shift ;;
        --bundle)
            [[ $# -ge 2 && -n "$2" ]] || { echo "Error: --bundle requires a path." >&2; exit 1; }
            BUNDLE_PATH="$2"
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Error: unknown flag '$1'." >&2; usage >&2; exit 1 ;;
    esac
done

cd "${ROOT_DIR}"

FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=1; }
pass() { echo "PASS: $*"; }

EXEC_PATH="${BUNDLE_PATH}/Contents/MacOS/${APP_NAME}"
PLIST_PATH="${BUNDLE_PATH}/Contents/Info.plist"
ICON_PATH="${BUNDLE_PATH}/Contents/Resources/AppIcon.icns"
ARTIFACTS_DIR="${ROOT_DIR}/build/release-artifacts"
DSYM_PATH="${ARTIFACTS_DIR}/${APP_NAME}.app.dSYM"
MANIFEST_PATH="${ARTIFACTS_DIR}/build-manifest.json"

if [[ ! -d "${BUNDLE_PATH}" || ! -x "${EXEC_PATH}" || ! -f "${PLIST_PATH}" ]]; then
    echo "FAIL: bundle incomplete at ${BUNDLE_PATH}" >&2
    exit 1
fi

if plutil -lint "${PLIST_PATH}" >/dev/null 2>&1; then
    pass "Info.plist lint OK"
else
    fail "Info.plist failed plutil -lint"
fi

python3 - "${PLIST_PATH}" <<'PY' || FAIL=1
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
checks = [
    ("CFBundleShortVersionString", "0.4.0"),
    ("CFBundleVersion", "4"),
    ("CFBundleIdentifier", "com.checkyoself.app"),
]
ok = True
for key, exp in checks:
    got = p.get(key)
    if got != exp:
        print(f"FAIL: Info.plist {key}={got!r}, expected {exp!r}", file=sys.stderr)
        ok = False
if "NSMotionUsageDescription" in p:
    print("FAIL: NSMotionUsageDescription must be absent from Info.plist", file=sys.stderr)
    ok = False
if ok:
    print("PASS: Info.plist version 0.4.0 (4), bundle ID com.checkyoself.app, NSMotionUsageDescription absent")
else:
    sys.exit(1)
PY

if [[ -s "${ICON_PATH}" ]]; then
    pass "AppIcon.icns present"
else
    fail "AppIcon.icns missing or empty at ${ICON_PATH}"
fi

ARCH_INFO="$(lipo -info "${EXEC_PATH}" 2>&1)"
if [[ "${ARCH_INFO}" == *"Non-fat file"* && "${ARCH_INFO}" == *"architecture: arm64"* ]]; then
    pass "Thin arm64 binary verified"
else
    fail "Expected thin arm64 binary, got: ${ARCH_INFO}"
fi

OTOOL_OUT="$(otool -L "${EXEC_PATH}")"
FORBIDDEN_LINKS="$(printf '%s\n' "${OTOOL_OUT}" | grep -E 'CFNetwork|/Network\.framework/|NetworkExtension|WebKit|CoreMotion' || true)"
if [[ -z "${FORBIDDEN_LINKS}" ]]; then
    pass "0 network frameworks and 0 CoreMotion linked"
else
    fail "Unexpected linked frameworks:\n${FORBIDDEN_LINKS}"
fi

if [[ -d "${DSYM_PATH}" ]]; then
    BIN_UUID="$(dwarfdump --uuid "${EXEC_PATH}" | awk '/arm64/ {print $2; exit}')"
    DSYM_UUID="$(dwarfdump --uuid "${DSYM_PATH}" | awk '/arm64/ {print $2; exit}')"
    if [[ -n "${BIN_UUID}" && "${BIN_UUID}" == "${DSYM_UUID}" ]]; then
        pass "dSYM UUID matches signed binary (${BIN_UUID})"
    else
        fail "dSYM UUID mismatch: bin=${BIN_UUID} dsym=${DSYM_UUID}"
    fi
else
    fail "Missing .dSYM at ${DSYM_PATH}"
fi

SIGNED_SHA="$(shasum -a 256 "${EXEC_PATH}" | awk '{print $1}')"
if [[ -f "${MANIFEST_PATH}" ]]; then
    python3 - "${MANIFEST_PATH}" "${BIN_UUID:-}" "${DSYM_UUID:-}" "${SIGNED_SHA}" <<'PY' || FAIL=1
import json, sys
path, bin_uuid, dsym_uuid, sha = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    m = json.load(f)
errs = []
if m.get("binaryUuid") != bin_uuid or m.get("dsymUuid") != dsym_uuid:
    errs.append(f"UUID mismatch in manifest: {m.get('binaryUuid')} / {m.get('dsymUuid')} vs {bin_uuid} / {dsym_uuid}")
if m.get("signedBinarySha256") != sha:
    errs.append(f"SHA-256 mismatch in manifest: {m.get('signedBinarySha256')} vs {sha}")
if m.get("version") != "0.4.0" or m.get("build") != 4:
    errs.append(f"Manifest version/build mismatch: {m.get('version')} ({m.get('build')})")
if errs:
    for e in errs:
        print(f"FAIL: {e}", file=sys.stderr)
    sys.exit(1)
print("PASS: build-manifest.json UUID, SHA-256, and version verified")
PY
else
    fail "Missing build manifest at ${MANIFEST_PATH}"
fi

if codesign --verify --strict --verbose=2 "${BUNDLE_PATH}" >/dev/null 2>&1; then
    pass "codesign --verify --strict passed"
else
    fail "codesign --verify --strict failed"
fi

CS_INFO="$(codesign -dvvv "${BUNDLE_PATH}" 2>&1)"
if printf '%s\n' "${CS_INFO}" | grep -qE 'flags=.*\(.*runtime.*\)'; then
    pass "Hardened Runtime enabled"
else
    fail "Hardened Runtime flag missing"
fi

if printf '%s\n' "${CS_INFO}" | grep -qE 'Signature=adhoc|flags=.*\(.*adhoc.*\)'; then
    if [[ "${ALLOW_ADHOC}" -eq 1 || "${CI_MODE}" -eq 1 ]]; then
        pass "Ad-hoc signature permitted by flag (--ci/--allow-adhoc)"
    else
        fail "Bundle is ad-hoc signed (persistent signing required unless --allow-adhoc/--ci)"
    fi
else
    pass "Persistent non-ad-hoc signature detected"
fi

ENT_XML="$(codesign -d --entitlements - --xml "${BUNDLE_PATH}" 2>/dev/null || true)"
if [[ -n "${ENT_XML}" ]]; then
    python3 -c '
import plistlib, sys
data = plistlib.loads(sys.stdin.buffer.read())
expected = {"com.apple.security.device.camera": True}
if data != expected:
    print(f"FAIL: unexpected entitlements {data!r} (expected {expected!r})", file=sys.stderr)
    sys.exit(1)
print("PASS: camera-only entitlement verified")
' <<< "${ENT_XML}" || FAIL=1
else
    fail "No embedded entitlements found"
fi

# Check tracked files for host home-directory leaks without embedding the literal prefix.
HOME_PREFIX="/""Users/"
GREP_RC=0
LEAKS="$(git grep -n "${HOME_PREFIX}" 2>/dev/null)" || GREP_RC=$?
if [[ "${GREP_RC}" -eq 1 ]]; then
    pass "0 host-home path leaks in tracked files"
elif [[ "${GREP_RC}" -eq 0 ]]; then
    fail "Host-home path leak(s) found in tracked files:\n${LEAKS}"
else
    fail "git grep failed with exit code ${GREP_RC}"
fi

for req in PRIVACY.md SECURITY.md CHANGELOG.md LICENSE README.md scripts/uninstall.sh; do
    if [[ -f "${ROOT_DIR}/${req}" ]]; then
        pass "Required file present: ${req}"
    else
        fail "Missing required file: ${req}"
    fi
done

if [[ "${FAIL}" -ne 0 ]]; then
    echo "Release verification FAILED." >&2
    exit 1
fi
echo "Release verification PASSED."
