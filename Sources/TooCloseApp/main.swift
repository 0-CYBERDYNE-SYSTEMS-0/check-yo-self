import AppKit
import Foundation

// Self-exec dispatch: check worker flags BEFORE touching AppKit/NSApplication so
// `--probe` and `--stream` stay headless, fast, and release 100% of camera/Vision RAM on exit.
let args = CommandLine.arguments
if args.contains("--probe") {
    ProbeWorker.runSingleProbe(timeoutSec: 1.4)
} else if args.contains("--stream") {
    var interval: TimeInterval = 0.45
    if let idx = args.firstIndex(of: "--interval"),
       idx + 1 < args.count,
       let parsed = Double(args[idx + 1]) {
        interval = parsed
    }
    ProbeWorker.runStream(intervalSec: interval)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Pure menu-bar accessory app: zero Dock icon, zero default windows, ~13 MB lifetime footprint.
        NSApp.setActivationPolicy(.accessory)
        controller = MenuBarController()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
