# Changelog

All notable changes to **Check Yo Self** (`com.checkyoself.app`) are documented in this file.

## `v0.4.0` — Technical Pilot Release (2026-12-31)

> **Identity note:** `v0.4.0` is the first release published as **Check Yo Self** (`/Applications/check-yo-self.app`, `com.checkyoself.app`). It is distinct from legacy **`TooClose v0.3.0`** (`/Applications/TooClose.app`, `com.tooclose.app`). There is no automatic preference import or automatic rollback into `TooClose`; remove or quit `TooClose` manually before using Check Yo Self, and recalibrate once after install.

### Added
- **Packaging & app icon:** Added `packaging/CheckYoSelf.entitlements` (camera-only: `com.apple.security.device.camera = true`), deterministic `scripts/generate-icon.swift`, and compiled `packaging/AppIcon.icns` (`CFBundleIconFile = AppIcon`, `LSApplicationCategoryType = public.app-category.healthcare-fitness`).
- **Release verification & distribution scripts:** Added `scripts/verify-release.sh`, `scripts/package-download.sh` (`.zip`, `.dmg`, `SHA256SUMS.txt`), `scripts/install-direct.sh` (signature-checked atomic install with rollback), and `scripts/uninstall.sh` (`--remove-defaults`, idempotent `--unregister-login-item`, leaves `TooClose` untouched).
- **CI workflow:** Added `.github/workflows/ci.yml` targeting `macos-15` (toolchain check, `bash -n scripts/*.sh`, `CheckYoSelfCoreTests` + `CheckYoSelfRuntimeTests`, ad-hoc bundle build, and `scripts/verify-release.sh --ci --allow-adhoc`).
- **Documentation:** Added `PRIVACY.md`, `SECURITY.md`, and `CHANGELOG.md`, and rewrote `README.md` with accurate architecture, prerequisites, shortcuts, direct-download + source-build installs, `TooClose` coexistence guidance, and agent-ready verification prompts.

### Changed
- **`scripts/bundle.sh`:** Strict CLI flag validation (`--version`, `--build`, `--allow-dirty`, `--allow-adhoc`, `--install`), clean-worktree enforcement by default, thin `arm64` build & `lipo` assertion, pre-sign `.dSYM` generation matched via Mach-O `LC_UUID`, Hardened Runtime (`--options runtime`) + camera-only entitlement without `--deep`, persistent identity requirement unless `--allow-adhoc`, `build/release-artifacts/build-manifest.json`, and atomic `/Applications` install with graceful `TERM` → `KILL` shutdown and rollback.
- **`scripts/setup-signing.sh`:** Replaced static `argv` passphrase and `-T /usr/bin/security` ACL with a `0600` CSPRNG temp passphrase file, LibreSSL / OpenSSL 3 & 4 handling (`-legacy`), inline Swift `SecPKCS12Import` restricted to `/usr/bin/codesign` only, `security add-trusted-cert` for Code Signing, and `--dry-run` / `--test-cert-gen` validation mode.
- **`scripts/test.sh`:** Applies the CLT testing plugin path only when `xcode-select -p` equals `/Library/Developer/CommandLineTools` and the plugin directory exists.
- **`Info.plist` metadata:** Updated to `0.4.0` (build `4`), added copyright string, updated `NSCameraUsageDescription` to reflect both brief pulsed checks and optional sustained streaming (`Live Meter` / `Continuous` mode), and removed `NSMotionUsageDescription`.
- **Claims accuracy:** Removed unmeasured memory/CPU/power claims (`~13 MB`, `~200 MB`, `0.0% CPU`, `>93%`, `0.5s`, `0 W` after `45s`), clarified lazy `AVFoundation`/`Vision` linkage, documented `±22°` lid-angle clamping / `50°` FOV / `AppleClamshellState` fallback, and labeled `Continuous (2s)` as **Recommended Plugged In — High Camera CPU**.

### Removed
- **Out of scope for `v0.4.0`:** Removed `AirPods Only` (`CoreMotion` / `NSMotionUsageDescription`) from the `v0.4.0` release scope and documentation.

### Legacy Reference
- **`TooClose v0.3.0` (2026-12-20):** Prior GitHub release targeting `/Applications/TooClose.app` (`com.tooclose.app`) with no attached release assets. Left untouched by Check Yo Self tooling.
