# Contributing to Check Yo Self

Thank you for helping improve **Check Yo Self** (`com.checkyoself.app`).

## Requirements

- **Hardware:** Apple Silicon Mac (`arm64`)
- **OS:** Stable `macOS 15.0+`
- **Toolchain:** Swift 6 (Xcode 16+ or macOS Command Line Tools), `openssl`, `iconutil`, and `codesign`

## Architecture Overview

- `Sources/CheckYoSelfCore/` — Pure Swift 6 (`Sendable`, zero AppKit/AVFoundation) posture state machine, calibration, lid-angle compensation (`±22°`, `50°` FOV), and models.
- `Sources/CheckYoSelfRuntime/` — Headlessly testable runtime guards, IPC protocol (`64 KiB` cap), worker authentication, retry circuit breaker, Center Stage recovery breadcrumb, and `SettingsStore`.
- `Sources/CheckYoSelfApp/` — Native AppKit menu-bar host, ephemeral `--probe` / `--stream` workers, hardware gates, Live Posture Meter HUD, and click-through visual alert overlays.
- `Tests/CheckYoSelfCoreTests/` & `Tests/CheckYoSelfRuntimeTests/` — Swift Testing suites run headlessly via `./scripts/test.sh`.

## Local Development Loop

```bash
# 1. Verify shell script syntax & run all headless unit + runtime tests
bash -n scripts/*.sh && ./scripts/test.sh

# 2. Build a local ad-hoc arm64 bundle for development testing
./scripts/bundle.sh --allow-adhoc --allow-dirty

# 3. Run the 18-point release verification gate
./scripts/verify-release.sh --ci --allow-adhoc
```

If you want macOS Camera TCC permission to persist across local rebuilds, run `./scripts/setup-signing.sh` once and then use `./scripts/bundle.sh --install` and `./scripts/verify-release.sh` (without `--allow-adhoc`).

## Engineering Guardrails

1. **Zero network egress:** Never link `CFNetwork`, `Network.framework`, `NetworkExtension`, `WebKit`, or `CoreMotion`. `scripts/verify-release.sh` enforces this with `otool -L` in CI.
2. **macOS SDK safety:**
   - Do not use `AVCaptureSessionInterruptionReasonKey`, `AVCaptureSessionInterruptionReason`, or `AVCaptureDevice.systemPressureState` (`API_UNAVAILABLE(macos)`).
   - Never mutate `AVCaptureDevice.isCenterStageEnabled` while `AVCaptureDevice.centerStageControlMode == .user`.
   - Keep `AVFrameRateRange` wrapped behind `FrameRateRangeSpec` so runtime tests stay headless.
3. **Zero host-home path leaks:** Never commit absolute local user directory paths in tracked files.
4. **Measured claims only:** Do not add unmeasured RAM, CPU, latency, or wattage numbers to docs or UI copy without reproducible hardware measurements and OS/chip footnotes.
5. **Legacy isolation:** Never modify `/Applications/TooClose.app` or `com.tooclose.app` preferences from scripts or app code.

## Pull Requests

1. Fork or create a short-lived feature/fix branch off `main`.
2. Keep changes focused and add unit tests in `CheckYoSelfCoreTests` or `CheckYoSelfRuntimeTests` for logic changes.
3. Run the verification commands above before opening a PR; CI on `macos-15` must pass cleanly.

By contributing, you agree that your contributions will be licensed under the repository's [MIT License](LICENSE) and follow the [Code of Conduct](CODE_OF_CONDUCT.md).
