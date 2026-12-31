# Security Policy — Check Yo Self (`v0.4.0`)

## Supported Scope

Security updates and triage currently apply to **`check-yo-self` `v0.4.0`** (`com.checkyoself.app`, Apple Silicon `arm64`, stable `macOS 15.0+`). Legacy `TooClose v0.3.0` (`com.tooclose.app`) is unsupported and out of scope.

## Security Model & Protections

- **Hardened Runtime & minimal entitlements:** Signed bundles enforce `--options runtime` and carry only `com.apple.security.device.camera = true` (`packaging/CheckYoSelf.entitlements`). No other entitlements, no `NSMotionUsageDescription`, and no `--deep` signing flags are permitted.
- **Zero-egress boundary:** `scripts/verify-release.sh` checks `otool -L` to ensure zero network frameworks (`CFNetwork`, `Network.framework`, `NetworkExtension`, `WebKit`) and zero `CoreMotion` are linked.
- **Self-exec worker isolation & parent authentication:** Headless worker modes (`--probe`, `--stream`) are launched with a scrubbed environment allowlist (never inheriting arbitrary caller environment variables). To prevent confused-deputy Camera TCC reuse via LaunchServices (`open -n -a ... --args --stream`), worker entry points validate that they were spawned directly by an authentic parent instance (`getppid() != 1`, non-file `S_ISFIFO` stdin pipe, `SecCodeCopyGuestWithAttributes` code-signing match, and a per-spawn CSPRNG handshake token).
- **Safe local signing setup (`scripts/setup-signing.sh`):** Generates a CSPRNG PKCS#12 passphrase via `openssl rand -hex 24` into a `0600` file inside a `0700` `mktemp -d` directory (wiped on `EXIT`), passes `-passout file:...` with zero secrets in `argv`, handles both LibreSSL and OpenSSL 3/4 (`-legacy`), imports via `Security.framework` `SecPKCS12Import` with `SecAccess` restricted strictly to `/usr/bin/codesign` (never `-T /usr/bin/security`), and marks the local certificate trusted for Code Signing.
- **Atomic installation & rollback:** `scripts/bundle.sh --install` and `scripts/install-direct.sh` verify `codesign --verify --strict --verbose=2` on staging bundles in `/Applications` before swapping, restoring the previous bundle automatically on failure.
- **No Mac App Store / no App Sandbox:** App Sandbox is intentionally not enabled because reading the MacBook hinge-angle sensor via `IOHIDManager` and spawning self-exec workers are incompatible with sandbox restrictions. Do not grant unexpected permissions (Input Monitoring, Microphone, Screen Recording, or Full Disk Access) — Check Yo Self does not require them.

## Verifying a Build

Run the automated release verifier against your bundle:

```bash
./scripts/verify-release.sh --bundle build/check-yo-self.app
```

It validates `Info.plist`, version/build/bundle ID, `AppIcon.icns`, absence of `NSMotionUsageDescription`, thin `arm64`, linked frameworks, `.dSYM` / binary `LC_UUID` match, `build-manifest.json` SHA-256, strict `codesign` verification, Hardened Runtime flag, camera-only entitlement, persistent (non-ad-hoc) signing, absence of host-home path leaks in tracked files, and required documentation files.

For downloaded archives, verify checksums before installing:

```bash
shasum -a 256 -c build/release-artifacts/SHA256SUMS.txt
```

## Reporting a Vulnerability

Please **do not** open a public issue containing exploit steps, private keys, or diagnostic logs with sensitive paths.

1. Use GitHub's private **Security Advisories** workflow at:
   `https://github.com/0-CYBERDYNE-SYSTEMS-0/check-yo-self/security/advisories`
2. Include the affected version (`v0.4.0`), macOS version (`sw_vers`), signing mode (persistent vs. ad-hoc), minimal reproduction steps, and expected vs. actual behavior.
3. Redact any personal paths or usernames before attaching logs or `Copy Diagnostics` output.

We aim to acknowledge reports promptly and coordinate fixes before public disclosure.
