# HANDOFF — Check Yo Self (`v0.4.0`)

**Updated:** `2027-01-02` · **Repository:** `0-CYBERDYNE-SYSTEMS-0/check-yo-self` (`PUBLIC`, MIT) · **Current Status:** `v0.4.0` (build `4`) merged to `main`, tagged, built on GitHub Actions `macos-15`, and published live on GitHub Releases.

---

## 1. Current Verified State

| Dimension | Verified Value |
|---|---|
| **Branch & `HEAD`** | `main` @ `99c549cc1591d80e31a539e96d602f8fd13ca7fd` (`feat(v0.4.0): Check Yo Self release hardening, direct-download packaging & macos-15 CI/release (#1)`) |
| **Latest GitHub Release** | [`Check Yo Self v0.4.0`](https://github.com/0-CYBERDYNE-SYSTEMS-0/check-yo-self/releases/tag/v0.4.0) (published `2026-12-31T21:35:10Z`, built on GitHub Actions `macOS 15.8.3 (24H241)` / `Apple Swift 6.1.2`) |
| **Published Release Assets** | `check-yo-self-0.4.0-arm64.dmg` (`2,175,094` B), `check-yo-self-0.4.0-arm64.zip` (`1,824,841` B), `SHA256SUMS.txt` (`192` B), `build-manifest.json` (`539` B) |
| **CI & Release Workflows** | `.github/workflows/ci.yml` (`macos-15` tests + bundle + `verify-release.sh` + `.dmg`/`.zip` artifact upload) and `.github/workflows/release.yml` (tag `v*` auto-build + GitHub Release publish) — last 5 runs all green (`✓`) |
| **Automated Test Suite** | `./scripts/test.sh` → `52/52` passing (`27/27` `CheckYoSelfCoreTests` + `25/25` `CheckYoSelfRuntimeTests` across 5 suites) |
| **Release Verifier** | `./scripts/verify-release.sh --ci --allow-adhoc` → `18/18` PASS (thin `arm64`, Hardened Runtime, camera-only entitlement, 0 network frameworks & 0 `CoreMotion` via `otool -L`, `.dSYM` `LC_UUID` match, 0 host-home path leaks in tracked files) |
| **Local Host Install** | `/Applications/check-yo-self.app` installed via live `curl ... \| bash` from GitHub `v0.4.0` (`macos-15` build), `codesign --verify --strict` valid; `com.checkyoself.app` defaults show `hasSeenWelcome = 1`, saved `checkyoself.baseline`, `alertStyle = neonFrame`, `sensitivity = relaxed`, `liveMeterDrawer = logs` |
| **Legacy Coexistence** | `/Applications/TooClose.app` (Dec 19) and `com.tooclose.app` defaults remain untouched; `TooClose v0.3.0` tag (`98a589f`) preserved untouched |
| **Ignored Local Docs** | `docs/release/` is gitignored (`.gitignore`) and preserved untouched on disk (Dec 26 drafts, Dec 31 6-track audit `leadership-readout.md` / `release-readiness-audit.html`, and Dec 31 `revisions/2026-12-31-0122/` decision brief & implementation spec) |

---

## 2. Architecture & Codebase Map

| Target / Folder | Role |
|---|---|
| `Sources/CheckYoSelfCore/` | Pure Swift 6 (`Sendable`, zero AppKit/AVFoundation) posture state machine (`PostureStateMachine.swift`) and models (`PostureModels.swift`): calibration, lean/duck/tilt math, yaw/glance/hysteresis rules, `±22°` lid compensation (`50°` FOV), 3-tier palettes, 80-entry decision trace ring buffer. |
| `Sources/CheckYoSelfRuntime/` | Headlessly testable runtime library (`10` files): `FrameDurationSelector` (`FrameRateRangeSpec`), `WorkerBudgets`, `WorkerCLIValidator` + `WorkerParentAuth`, `ProbeProtocol` + `LineAccumulator` (`64 KiB` cap) + `OrderedWireEventChannel`, `SerializedWorkerCoordinator`, `WorkerRetryCircuitBreaker`, `CenterStageBreadcrumb`, `SettingsStore`, `RuntimeGuards` (`TooCloseConflictGuard`, `LegacyAirPodsContainment`, `CallYieldCoordinator`, `LidSensorRetryPolicy`, `SystemPowerGateState`, `PermissionTraceRateLimiter`, `MeterBarMath`, `DiagnosticsFormatter`), `AppLogger` (`os.Logger` + `4 KiB` `StderrRingBuffer`). |
| `Sources/CheckYoSelfApp/` | Native AppKit + hardware shell (`12` files): `main.swift` (CLI dispatch + GUI-only `flock` single-instance guard + `SIGTERM`/`SIGINT`), `ProbeWorker.swift`, `ProbeProcessManager.swift`, `CaptureController.swift`, `VisionPostureEngine.swift`, `HardwareGates.swift` (SPU HID `0x05AC:0x8104` + `AppleClamshellState` + CMIO monitor + `SystemPowerGate`), `MenuBarController.swift`, `LiveMeterPanel.swift`, `VisualNudgeOverlay.swift`, `AirPodsPostureProvider.swift` (compiled out via `#if ENABLE_AIRPODS`). |
| `Tests/CheckYoSelfCoreTests/` | `27` pure posture/math/model tests. |
| `Tests/CheckYoSelfRuntimeTests/` | `25` headless runtime/IPC/security/guard tests across `5` suites. |
| `packaging/` | `CheckYoSelf.entitlements` (camera-only: `com.apple.security.device.camera = true`), `AppIcon.icns` (`1024×1024`, generated deterministically by `scripts/generate-icon.swift`). |
| `scripts/` | `test.sh` (CLT-aware), `setup-signing.sh` (0600 CSPRNG passfile, LibreSSL + OpenSSL 3/4, Swift `SecPKCS12Import`, `/usr/bin/codesign`-only ACL), `bundle.sh` (fail-closed signing, Hardened Runtime, `.dSYM` `LC_UUID`, manifest, atomic install), `verify-release.sh` (18 checks), `package-download.sh` (`.dmg` + `.zip` + `SHA256SUMS.txt` w/ `hdiutil` retry), `install-direct.sh` (local or GitHub `curl \| bash` with SHA-256 + `codesign` + quarantine clear), `uninstall.sh` (idempotent `--unregister-login-item`, `--remove-defaults`, never touches `TooClose`). |

---

## 3. Key Architectural Constraints & Known Traps

- **No Mac App Store / No App Sandbox:** SPU `IOHIDManager` lid sensor (`0x05AC:0x8104`) and self-exec `Process` workers are incompatible with App Sandbox. Distribution is direct download (`.dmg`/`.zip`/`install-direct.sh`) or build-from-source.
- **Unsigned Direct-Download Trade-Off:** GitHub Release builds use `--options runtime` + ad-hoc signing (`--allow-adhoc`) because no Apple Developer ID cert is configured. Users installing via `.dmg`/`.zip` must clear quarantine once (`xattr -cr` or Privacy & Security → Open Anyway) or run `install-direct.sh`. Camera TCC may re-prompt on upgrades unless the user builds locally with `./scripts/setup-signing.sh` (or Developer ID signing is added later).
- **macOS SDK Guardrails (Do Not Regress):**
  - Never use `AVCaptureSessionInterruptionReasonKey`, `AVCaptureSessionInterruptionReason`, or `AVCaptureDevice.systemPressureState` (`API_UNAVAILABLE(macos)`).
  - Never write `AVCaptureDevice.isCenterStageEnabled` while `AVCaptureDevice.centerStageControlMode == .user` (throws uncatchable `NSInvalidArgumentException`).
  - Keep `AVFrameRateRange` wrapped behind `FrameRateRangeSpec` (`AV_INIT_UNAVAILABLE` prevents direct test instantiation).
  - Keep `scripts/verify-release.sh` zero-host-path check green: never commit absolute local home directory paths in any tracked file.
- **Git Push Auth Note:** On this workstation, the HTTPS `gh` OAuth token (`repo`, `gist`, `read:org`) lacks `workflow` scope. Pushing commits that touch `.github/workflows/*` requires SSH transport (`git push git@github.com:0-CYBERDYNE-SYSTEMS-0/check-yo-self.git <ref>`).
- **Cut / Deferred Features:** `AirPods Only` is intentionally excluded from `v0.4.0` (`#if ENABLE_AIRPODS` off, `NSMotionUsageDescription` absent, `CoreMotion` unlinked, pre-seeded `airPodsOnly` defaults pause safely without activating the camera).

---

## 4. Quick Verification Commands

```bash
# 1. Syntax + full headless unit & runtime test suites (52 tests)
bash -n scripts/*.sh && ./scripts/test.sh

# 2. Local dev build + 18-point release check (requires --allow-adhoc if 0 local Keychain certs)
./scripts/bundle.sh --allow-adhoc --allow-dirty
./scripts/verify-release.sh --ci --allow-adhoc

# 3. Persistent local signing (one-time Keychain trust prompt so Camera TCC survives rebuilds)
./scripts/setup-signing.sh
./scripts/bundle.sh --install
./scripts/verify-release.sh

# 4. Inspect live app logs & verify zero open network sockets
pgrep -fl check-yo-self
lsof -nP -a -p "$(pgrep -x check-yo-self | head -n 1)" -i
log show --last 10m --predicate 'subsystem == "com.checkyoself.app"'
```

---

## 5. Immediate Engineering Follow-Ups (`v0.4.1` Candidates)

1. **Interactive hardware verification gaps:** Complete a 5-minute live Zoom / FaceTime / Google Meet active-`--stream` call-yield + Center Stage test on physical MacBook hardware (`G-05`), plus Light/Dark Mode + Reduce Motion/Transparency check (`G-06`).
2. **Minor docs/CI cleanups:** Add `.github/workflows/release.yml` and GitHub-download `install-direct.sh` note to `CHANGELOG.md`; bump `actions/checkout@v4` to a Node 24-compatible major version before GitHub removes Node 20 runner support.
3. **Optional post-launch upgrades:** Personal Homebrew Cask tap (`brew install --cask ...`), measured `macOS 15` RSS/CPU/probe-latency benchmarks with hardware footnotes, `AirPods Only` repair (only with physical AirPods 3/4/Pro/Max hardware), and Developer ID + `notarytool` integration in `release.yml` if user demand justifies removing the unsigned Gatekeeper step.
