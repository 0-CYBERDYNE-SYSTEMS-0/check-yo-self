# check-yo-self

A lightweight, 100% local macOS menu-bar utility for Apple Silicon that notices when you lean too close to the screen or duck/slouch while working.

> **Direct Download (`v0.4.0`):** Distributed directly via GitHub Releases (`.dmg`, `.zip`, one-line installer, or build from source) for Apple Silicon MacBooks running `macOS 15+`. Not distributed on the Mac App Store (App Sandbox is incompatible with the MacBook hinge-angle HID sensor and self-exec worker model).

## Prerequisites

- **Hardware:** Apple Silicon MacBook (`arm64`, built-in camera; M4 SPU hinge-angle sensor supported with `AppleClamshellState` closed-lid fallback on other Macs).
- **OS:** Stable `macOS 15.0` or later (`LSMinimumSystemVersion = 15.0`). Intel (`x86_64`) and `macOS < 15` are not supported.
- **Building from source (optional):** Swift 6 toolchain (Xcode 16+ or macOS Command Line Tools), `openssl`, `iconutil`, and `codesign`.

## Install

### Option 1 — Direct Download from GitHub Releases (`.dmg` or `.zip`)

1. Download `check-yo-self-0.4.0-arm64.dmg` (or `.zip`) and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/0-CYBERDYNE-SYSTEMS-0/check-yo-self/releases/latest).
2. *(Optional)* Verify the download checksum:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt
   ```
3. Open the `.dmg` and drag **check-yo-self.app** into **Applications** (or unzip and move it to `/Applications`).
4. **First-launch Gatekeeper step (unsigned direct download):** Check Yo Self is shipped with Hardened Runtime enabled (`--options runtime`) and ad-hoc signing—without Apple Developer notarization—so macOS quarantines browser downloads. Clear quarantine and launch once:
   ```bash
   xattr -cr /Applications/check-yo-self.app && open /Applications/check-yo-self.app
   ```
   *(Alternatively, try opening the app once, then approve it under **System Settings → Privacy & Security → Open Anyway**.)*

> **Note on updates & Camera permission:** Because pre-built GitHub binaries are ad-hoc signed, macOS may ask you to re-grant Camera access after upgrading to a newer downloaded version. If you want Camera permission and Launch at Login to persist seamlessly across rebuilds, use **Option 3 (Build from Source)** with `./scripts/setup-signing.sh`.

### Option 2 — One-Line Direct Installer (Verifies SHA-256 & Signature)

Downloads the latest `arm64` release `.zip` and `SHA256SUMS.txt`, verifies SHA-256 and strict `codesign`, clears quarantine on the staged bundle, atomically installs `/Applications/check-yo-self.app`, and launches it:

```bash
curl -fsSL https://raw.githubusercontent.com/0-CYBERDYNE-SYSTEMS-0/check-yo-self/main/scripts/install-direct.sh | bash
```

You can also pass a local `.dmg` or `.zip` directly:

```bash
./scripts/install-direct.sh ~/Downloads/check-yo-self-0.4.0-arm64.dmg
```

### Option 3 — Build from Source (Persistent Local Signing)

```bash
# One-time: create and trust a local code-signing identity so Camera TCC survives rebuilds
./scripts/setup-signing.sh

# Build arm64 release, generate .dSYM + icon + manifest, sign (Hardened Runtime), and atomically install
./scripts/bundle.sh --install

# Launch from /Applications (no Dock icon)
open /Applications/check-yo-self.app
```

To package local `.zip` and `.dmg` archives from your built bundle:

```bash
./scripts/package-download.sh --version 0.4.0 --bundle build/check-yo-self.app
```

> **Keychain trust note:** `scripts/setup-signing.sh` generates a 10-year local certificate using a `0600` temp passphrase file (no password in `argv`), restricts the private-key ACL to `/usr/bin/codesign` only, and marks it trusted for Code Signing in your login Keychain. macOS may prompt once for your login password to approve trust. If `security find-identity -v -p codesigning` does not yet list `"CheckYoSelf Local Signing"` as valid, set **Code Signing → Always Trust** for it in Keychain Access. Use `--dry-run` to validate certificate/PKCS#12 creation without touching Keychain.

> **Ad-hoc build flag:** Passing `--allow-adhoc` to `scripts/bundle.sh` is intended for CI, direct unsigned downloads, and local experimentation.

## Using Check Yo Self

1. Click the menu-bar posture icon to open the control menu.
2. Sit comfortably upright and click **Calibrate Upright Posture** (`⌘K` when the menu is open). Grant Camera access once when prompted.
3. Choose a cadence under **Check Every**:
   - **Smart Pulse (`8s / 18s`)** — default adaptive polling that backs off while idle.
   - **Fixed intervals (`5s`, `10s`, `15s`, `20s`)** — periodic pulsed checks.
   - **Continuous (`2s`) — Recommended Plugged In — High Camera CPU** — sustained streaming for rapid feedback while on AC power.
4. Pick a **Hold Before Alert** delay (`1.5s`, `2.0s`, `3.5s`), **Sensitivity**, **Visual Alert** style, and **Alert Color**.
5. Open **Live Posture Meter** (`⌘T` with menu open) for the live 2D posture radar and separate **Duck / Drop** and **Head Tilt** bars, **Tune** controls, and **Logs** (`⌘L` with menu open) for decision traces and camera-free diagnostics.
6. Use **Reset Calibration** anytime to clear the saved baseline and recalibrate cleanly.
7. Enable **Launch at Login** in the menu if you want Check Yo Self to start automatically at login.

### Keyboard Shortcuts

- **With the menu-bar menu open:** `⌘K` Calibrate · `⌘P` Pause / Resume · `⌘T` Live Posture Meter · `⌘L` Decision Traces Log · `⌘Q` Quit.
- **Inside the Live Posture Meter HUD:** `Esc` or `⌘W` closes the panel · `⌘C` copies diagnostics text.

## Architecture & Privacy Design

- **Lazy framework linkage & ephemeral workers:** The menu-bar host process links `AVFoundation` and `Vision` lazily without opening capture sessions itself. By default, checks run in short-lived `check-yo-self --probe` subprocesses that exit immediately so macOS reclaims camera and Vision memory on exit. Sustained streaming (`--stream`) runs only when explicitly needed (Live Meter, calibration, active alerting, or Continuous mode).
- **100% local, zero egress:** Zero network frameworks are linked, no telemetry or crash reporting exists, no frames are saved to disk, and there is no cloud sync or auto-updater. See [PRIVACY.md](PRIVACY.md) and [SECURITY.md](SECURITY.md).
- **Hinge-angle & call safety:** Lid-angle compensation is clamped to `±22°` using a `50°` assumed vertical camera FOV and reads the M4 SPU hinge sensor when available (falling back to `AppleClamshellState` closed-lid gating on other Macs). Center Stage override state is tracked atomically and restored on exit or next launch.
- **Diagnostics without camera activation:** Opening **Logs**, **Copy Diagnostics**, or custom color controls does not start the camera; structured events are logged locally via `os.Logger`.

## Migrating from `TooClose v0.3.0`

Check Yo Self (`com.checkyoself.app`) is distinct from legacy `TooClose v0.3.0` (`/Applications/TooClose.app`, `com.tooclose.app`).

- **Conflict guard, no auto-import:** If `/Applications/TooClose.app` is installed, remove or quit `TooClose` manually before running Check Yo Self to avoid competing posture alerts. Check Yo Self does **not** automatically import `com.tooclose.app` preferences and does **not** perform automatic rollback into `TooClose`; recalibrate once after installing.
- **No modifications to `TooClose`:** Neither `bundle.sh`, `install-direct.sh`, nor `uninstall.sh` deletes or alters `/Applications/TooClose.app` or `com.tooclose.app`.

## Verify & Test

```bash
# Run unit & runtime test suites (handles CLT testing plugin path automatically)
./scripts/test.sh

# Verify shell syntax across all scripts
bash -n scripts/*.sh

# Validate bundle metadata, thin arm64, UUID/dSYM match, manifest, Hardened Runtime,
# camera-only entitlement, zero network/CoreMotion linkage, docs, and path hygiene
./scripts/verify-release.sh
# (Add --ci --allow-adhoc when validating an ad-hoc CI build.)
```

## Uninstall

```bash
# Stop app, unregister Launch at Login, remove app bundle, caches, and support files
# (preserves com.checkyoself.app defaults)
./scripts/uninstall.sh

# Full removal including com.checkyoself.app UserDefaults
./scripts/uninstall.sh --remove-defaults
```

`scripts/uninstall.sh` never touches `/Applications/TooClose.app` or `com.tooclose.app`.

## Agent Prompts

### Install & Configure

```text
Install and verify check-yo-self on this Apple Silicon Mac (macOS 15+):
- Fast direct download: run `curl -fsSL https://raw.githubusercontent.com/0-CYBERDYNE-SYSTEMS-0/check-yo-self/main/scripts/install-direct.sh | bash` (verifies SHA-256 + strict codesign, clears quarantine on the unsigned download, atomically installs `/Applications/check-yo-self.app`, and launches it).
- Or from a local repo clone (persistent Camera permission across rebuilds):
  1. Run `bash -n scripts/*.sh && ./scripts/test.sh` and confirm all tests pass.
  2. Run `./scripts/setup-signing.sh` (use `--dry-run` first to test without touching Keychain; never pass passwords on argv or commit certs/keys).
  3. Run `./scripts/bundle.sh --install` (add `--allow-adhoc` only if skipping local Keychain signing).
  4. Run `./scripts/verify-release.sh` (pass `--ci --allow-adhoc` for ad-hoc bundles) and report PASS/FAIL for each check.
- Never modify `/Applications/TooClose.app` or `com.tooclose.app`.
```

### Guided Verification Demo

```text
Walk me through verifying check-yo-self v0.4.0 after launch:
1. Check `open /Applications/check-yo-self.app` and confirm only one menu-bar instance is running (`pgrep -fl check-yo-self`).
2. Guide me through Camera TCC grant, upright calibration (`⌘K` with menu open), Smart Pulse vs Continuous (2s) trade-offs, opening Live Posture Meter (`⌘T`), inspecting Logs (`⌘L`) and Copy Diagnostics (`⌘C`), and Reset Calibration.
3. Verify zero outbound network egress (`lsof -nP -a -p <PID> -i`) and confirm `PRIVACY.md` and `SECURITY.md` guarantees.
4. When done, show how `./scripts/uninstall.sh` (or `--remove-defaults`) cleanly removes check-yo-self without affecting TooClose.
```

## License

MIT — see [LICENSE](LICENSE). See [CHANGELOG.md](CHANGELOG.md) for `v0.4.0` release notes.
