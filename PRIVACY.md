# Privacy Policy — Check Yo Self (`v0.4.0`)

Check Yo Self is designed to be **100% local**. Your camera images and posture readings never leave your Mac.

## What Check Yo Self Does **Not** Do

- **Zero network egress:** Check Yo Self links no networking frameworks (`CFNetwork`, `Network.framework`, `NetworkExtension`, `WebKit`), makes zero outbound HTTP/socket requests, and includes no telemetry, analytics, crash reporting, cloud sync, or automatic updater.
- **Zero saved camera frames:** Video frames are processed in memory on-device using Apple's `Vision` framework and immediately discarded. No images or video recordings are written to disk.
- **No microphone or motion-sensor access:** `v0.4.0` requests only Camera permission (`com.apple.security.device.camera`). `NSMotionUsageDescription` is absent from `Info.plist`.
- **No access to legacy `TooClose` data:** Check Yo Self does not read, import, or delete `com.tooclose.app` preferences or `/Applications/TooClose.app`.

## Camera Usage

- Default monitoring (`Smart Pulse` and fixed intervals) spawns short-lived `check-yo-self --probe` worker processes that exit after completing a brief posture check, allowing macOS to reclaim camera and Vision memory.
- Sustained camera streaming (`check-yo-self --stream`) runs only during calibration, active alerting, when **Live Posture Meter** is actively streaming, or when you explicitly select **Continuous (`2s`) — Recommended Plugged In — High Camera CPU**.
- Opening **Logs**, **Copy Diagnostics**, or custom color pickers does **not** activate the camera.
- Camera access can be revoked anytime in **System Settings → Privacy & Security → Camera**.

## Local Data Stored on Your Mac

Check Yo Self stores only lightweight configuration and recovery state locally under your macOS user account:

- **Preferences (`UserDefaults` domain `com.checkyoself.app`):** Posture baseline ratios (numeric geometry only, no images), selected cadence/sensitivity/hold duration, alert style and color choices, pause state, and Launch at Login preference.
- **Caches & support files:** Single-instance lock file under `Library/Caches/com.checkyoself.app/` and Center Stage recovery breadcrumb (`center-stage-override.json`) under `Library/Application Support/check-yo-self/`.
- **Logs (`os.Logger`):** Local structured diagnostic events viewable through macOS unified logging (`log show`) and the in-app **Logs** view. Logs contain numeric posture ratios, gate states, and error codes — never camera images.
- **In-app decision trace buffer:** Recent events held in memory and cleared when the app quits.

## Diagnostics Sharing (User-Controlled Only)

- **Copy Diagnostics** (or `⌘C` in the Live Posture Meter HUD) copies a plain-text summary (version, OS, posture state/metrics, recent decision trace) to your local clipboard only when you explicitly click it. Nothing is transmitted automatically.
- Review clipboard contents before pasting them into any issue report or message.

## Data Retention & Removal

Use the included uninstaller to stop the app, unregister Launch at Login, and remove local files:

```bash
# Keep preferences (for reinstalling later)
./scripts/uninstall.sh

# Delete preferences (com.checkyoself.app) as well
./scripts/uninstall.sh --remove-defaults
```

You can also clear your saved posture baseline anytime inside the app via **Reset Calibration**.
