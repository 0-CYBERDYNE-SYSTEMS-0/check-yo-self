# check-yo-self

A lightweight, 100% local macOS menu-bar utility for Apple Silicon that notices when you lean too close to the screen or duck/hunch over—without weighing down your Mac.

## Quick Start & Install

```bash
# One-time: create a local code-signing cert so Camera permission survives future rebuilds
./scripts/setup-signing.sh

# Build, sign, and install into /Applications/check-yo-self.app
./scripts/bundle.sh --install

# Launch from /Applications (no Dock icon)
open /Applications/check-yo-self.app
```

1. Click the posture icon in your top-right menu bar.
2. Sit comfortably upright and click **Calibrate Upright Posture (2s)** (grant Camera access once when macOS asks—our local signing certificate keeps Camera permission persistent across future rebuilds).
3. Click **Open Live Posture Meter** (`⌘T`) for a compact draggable HUD with a live **2D Posture Radar** and 3-tier severity bars (**Green / Yellow / Red** or **Primary 3-Tier**). Toggle **`Tune`** for 6 custom-color visual alert styles + native macOS Color Wheel, or **`Logs`** (`⌘L`) for live **Decision Traces**.
4. Enable **Launch at Login** in the menu bar if you want Check Yo Self to start automatically when you log in.
5. Pick your cadence anytime under **Check Every** (`Smart Pulse 8s/18s`, `5s`, `10s`, `15s`, `20s`, `Continuous 2s`, or `AirPods Only`) and **Hold Before Alert** (`1.5s`, `2.0s`, `3.5s`).

## Why It Stays Out of Your Way

- **~13 MB lifetime RAM (ephemeral `--probe` worker):** The menu-bar app never loads `AVFoundation` or `Vision` into its own memory. Each posture check spawns a short-lived `check-yo-self --probe` helper for ~0.5 s and exits immediately so macOS reclaims **100%** of camera/IOSurface/SceneKit/Vision RAM (~200 MB) and drops `cameracaptured` back to **0.0% CPU**.
- **Smart Pulse default:** Checks every **8 s** while you're actively typing/mousing, relaxes to **18 s** while calmly reading, and pauses at **0 W** after 45 s away—keeping the camera off **>93%** of the workday.
- **Catches real ducking & slouching:** Triggers on vertical head drop even when your chin tilts up to keep reading the screen, and detects when your face drops near or below the bottom camera edge while typing.
- **Lid-angle aware & call-safe:** Reads your MacBook's built-in hinge angle sensor so tilting the display never causes false alerts, and automatically yields during Zoom/FaceTime/Meet calls.
- **Zero-camera option:** Switch **Check Every → AirPods Only** for camera-free head-tilt reminders with AirPods 3/4/Pro/Max.

## Tests

```bash
./scripts/test.sh
```

## License

MIT — see [LICENSE](LICENSE).
