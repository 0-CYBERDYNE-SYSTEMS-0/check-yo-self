#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${1:-CheckYoSelf Local Signing}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

# Check if certificate already exists in login keychain
if security find-certificate -c "${CERT_NAME}" "${KEYCHAIN}" >/dev/null 2>&1; then
    echo "Signing certificate '${CERT_NAME}' already exists in login keychain."
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

PASS="checkyoself-local-import"

echo "Creating 10-year local code-signing certificate '${CERT_NAME}'..."
openssl req -x509 -newkey rsa:2048 -days 3650 -nodes \
    -keyout "${TMP_DIR}/dev.key" \
    -out "${TMP_DIR}/dev.crt" \
    -subj "/CN=${CERT_NAME}" \
    -addext "basicConstraints=critical,CA:FALSE" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=codeSigning" \
    2>/dev/null

PKCS12_FLAGS=()
if openssl version 2>/dev/null | grep -qE '^OpenSSL 3\.'; then
    PKCS12_FLAGS+=(-legacy)
fi

openssl pkcs12 -export "${PKCS12_FLAGS[@]+"${PKCS12_FLAGS[@]}"}" \
    -in "${TMP_DIR}/dev.crt" \
    -inkey "${TMP_DIR}/dev.key" \
    -out "${TMP_DIR}/dev.p12" \
    -passout "pass:${PASS}"

security import "${TMP_DIR}/dev.p12" \
    -k "${KEYCHAIN}" \
    -P "${PASS}" \
    -T /usr/bin/codesign \
    -T /usr/bin/security >/dev/null

echo "Imported '${CERT_NAME}' into ${KEYCHAIN} (raw key files wiped)."
echo "Note: To prevent macOS from re-prompting on future rebuilds, ensure '${CERT_NAME}' is trusted for Code Signing in Keychain Access if codesign reports untrusted."
