#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="CheckYoSelf Local Signing"
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: ./scripts/setup-signing.sh [CERT_NAME] [--dry-run|--test-cert-gen]

Creates a 10-year local self-signed Code Signing identity so macOS Camera TCC
permissions persist across local rebuilds of check-yo-self.app.

Options:
  --dry-run, --test-cert-gen  Generate and validate cert + PKCS#12 in a temp
                              directory without modifying the login Keychain.
  -h, --help                  Show this help message.
EOF
}

POSITIONAL=()
for arg in "$@"; do
    case "${arg}" in
        --dry-run|--test-cert-gen) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Error: unknown flag '${arg}'" >&2; usage >&2; exit 1 ;;
        *) POSITIONAL+=("${arg}") ;;
    esac
done

if [[ "${#POSITIONAL[@]}" -gt 1 ]]; then
    echo "Error: expected at most one certificate name argument." >&2
    usage >&2
    exit 1
fi
if [[ "${#POSITIONAL[@]}" -eq 1 ]]; then
    CERT_NAME="${POSITIONAL[0]}"
fi

KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if [[ "${DRY_RUN}" -eq 0 ]]; then
    if security find-identity -v -p codesigning "${KEYCHAIN}" 2>/dev/null | grep -q "\"${CERT_NAME}\""; then
        echo "Valid signing identity '${CERT_NAME}' already exists in login keychain."
        exit 0
    fi
    if security find-certificate -c "${CERT_NAME}" "${KEYCHAIN}" >/dev/null 2>&1; then
        echo "Certificate '${CERT_NAME}' already exists in login keychain (verify trust in Keychain Access if codesign reports untrusted)."
        exit 0
    fi
fi

TMP_DIR="$(mktemp -d)"
chmod 700 "${TMP_DIR}"
trap 'rm -rf "${TMP_DIR}"' EXIT

PASS_FILE="${TMP_DIR}/p12.pass"
(
    umask 077
    openssl rand -hex 24 > "${PASS_FILE}"
)
chmod 600 "${PASS_FILE}"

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
if openssl version 2>/dev/null | grep -qE '^OpenSSL [34]\.'; then
    PKCS12_FLAGS+=(-legacy)
fi

openssl pkcs12 -export "${PKCS12_FLAGS[@]+"${PKCS12_FLAGS[@]}"}" \
    -in "${TMP_DIR}/dev.crt" \
    -inkey "${TMP_DIR}/dev.key" \
    -out "${TMP_DIR}/dev.p12" \
    -passout "file:${PASS_FILE}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
    CERT_TEXT="$(openssl x509 -in "${TMP_DIR}/dev.crt" -noout -subject -dates -text)"
    printf '%s\n' "${CERT_TEXT}" | head -n 3
    if ! printf '%s\n' "${CERT_TEXT}" | grep -q "Code Signing"; then
        echo "Error: generated certificate is missing Code Signing extendedKeyUsage." >&2
        exit 1
    fi
    openssl pkcs12 -info "${PKCS12_FLAGS[@]+"${PKCS12_FLAGS[@]}"}" -in "${TMP_DIR}/dev.p12" -noout -passin "file:${PASS_FILE}" >/dev/null 2>&1
    echo "Extended Key Usage: Code Signing (verified)"
    echo "Dry-run OK: verified certificate and PKCS#12 bundle in temp directory (Keychain untouched)."
    exit 0
fi

# Import PKCS#12 using Security.framework directly so no passphrase ever appears in argv
# and key ACL access is restricted strictly to /usr/bin/codesign (never /usr/bin/security).
swift - "${TMP_DIR}/dev.p12" "${PASS_FILE}" "${KEYCHAIN}" <<'SWIFT'
import Foundation
import Security

let args = CommandLine.arguments
guard args.count == 4 else {
    fputs("Internal error: expected p12, passfile, and keychain paths.\n", stderr)
    exit(1)
}
let p12URL = URL(fileURLWithPath: args[1])
let passURL = URL(fileURLWithPath: args[2])
let keychainPath = args[3]

let p12Data = try Data(contentsOf: p12URL)
let passphrase = try String(contentsOf: passURL, encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)

var keychain: SecKeychain?
let openStatus = SecKeychainOpen(keychainPath, &keychain)
guard openStatus == errSecSuccess, let targetKeychain = keychain else {
    fputs("Error: SecKeychainOpen failed (\(openStatus)).\n", stderr)
    exit(1)
}

var codesignApp: SecTrustedApplication?
let appStatus = SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &codesignApp)
guard appStatus == errSecSuccess, let trustedApp = codesignApp else {
    fputs("Error: SecTrustedApplicationCreateFromPath failed (\(appStatus)).\n", stderr)
    exit(1)
}

var access: SecAccess?
let accessStatus = SecAccessCreate(
    "CheckYoSelf Local Signing" as CFString,
    [trustedApp] as CFArray,
    &access
)
guard accessStatus == errSecSuccess, let restrictedAccess = access else {
    fputs("Error: SecAccessCreate failed (\(accessStatus)).\n", stderr)
    exit(1)
}

let options: [String: Any] = [
    kSecImportExportPassphrase as String: passphrase,
    kSecImportExportKeychain as String: targetKeychain,
    kSecImportExportAccess as String: restrictedAccess,
]

var importedItems: CFArray?
let importStatus = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &importedItems)
guard importStatus == errSecSuccess else {
    fputs("Error: SecPKCS12Import failed (\(importStatus)).\n", stderr)
    exit(1)
}
SWIFT

# Trust the self-signed certificate explicitly for Code Signing in the login keychain.
security add-trusted-cert -r trustRoot -p codeSign -k "${KEYCHAIN}" "${TMP_DIR}/dev.crt"

if security find-identity -v -p codesigning "${KEYCHAIN}" 2>/dev/null | grep -q "\"${CERT_NAME}\""; then
    echo "Imported and trusted '${CERT_NAME}' in ${KEYCHAIN} (temporary key/passphrase wiped)."
else
    echo "Imported '${CERT_NAME}' into ${KEYCHAIN}, but trust verification did not yet report it as valid." >&2
    echo "Open Keychain Access, inspect '${CERT_NAME}', and set Code Signing trust to Always Trust." >&2
    exit 1
fi
