import AppKit
import Darwin
import Foundation
import ServiceManagement
import CheckYoSelfRuntime

// 1. Strict CLI dispatch BEFORE touching AppKit/NSApplication so worker and helper modes stay
//    headless, fast, and never initialize WindowServer or duplicate the menu-bar icon.
switch WorkerCLIValidator.parse(arguments: CommandLine.arguments) {
case .failure(let error):
    fputs("Error: \(error.description)\n", stderr)
    _ = fflush(stderr)
    Darwin.exit(2)

case .success(.probe(let requireParentAuth)):
    // Always enforce parent-auth on `--probe` to close LaunchServices/CLI confused-deputy TCC access.
    _ = requireParentAuth
    ProbeWorker.runSingleProbe(timeoutSec: WorkerBudgets.probeWorkerTimeoutSec, requireParentAuth: true)

case .success(.stream(let intervalSec, let requireParentAuth)):
    // Always enforce parent-auth on `--stream` to close LaunchServices/CLI confused-deputy TCC access.
    _ = requireParentAuth
    ProbeWorker.runStream(intervalSec: intervalSec, requireParentAuth: true)

case .success(.restoreCenterStage):
    ProbeWorker.runRestoreCenterStage()

case .success(.unregisterLoginItem):
    let service = SMAppService.mainApp
    switch service.status {
    case .notRegistered, .notFound:
        Darwin.exit(0)
    default:
        do {
            try service.unregister()
            Darwin.exit(0)
        } catch {
            // Treat already-unregistered / not-found errors idempotently as exit 0 for uninstall.sh.
            let nsErr = error as NSError
            if nsErr.code == Int(ENOENT) || service.status == .notRegistered || service.status == .notFound {
                Darwin.exit(0)
            }
            fputs("Warning: could not unregister Login Item: \(error.localizedDescription)\n", stderr)
            _ = fflush(stderr)
            Darwin.exit(0)
        }
    }

case .success(.gui):
    break
}

@_silgen_name("flock")
private func bsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

// 2. Single-instance GUI guard via non-blocking exclusive `flock` (GUI launch only).
private func acquireSingleInstanceLockOrActivateExisting() -> Int32 {
    let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    let lockDir = cachesBase.appendingPathComponent("com.checkyoself.app", isDirectory: true)
    try? FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
    let lockURL = lockDir.appendingPathComponent("instance.lock", isDirectory: false)

    let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else {
        AppLogger.lifecycle.warning("Could not open single-instance lock file; continuing startup.")
        return -1
    }

    if bsdFlock(fd, LOCK_EX | LOCK_NB) != 0 {
        Darwin.close(fd)
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.checkyoself.app.activateExisting"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        Darwin.exit(0)
    }

    return fd
}

let instanceLockFD = acquireSingleInstanceLockOrActivateExisting()

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: MenuBarController?
    private var signalSources: [any DispatchSourceProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installTerminationSignalHandlers()
        controller = MenuBarController()
        AppLogger.lifecycle.info("Check Yo Self GUI launched.")
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()
        if instanceLockFD >= 0 {
            _ = bsdFlock(instanceLockFD, LOCK_UN)
            Darwin.close(instanceLockFD)
        }
        AppLogger.lifecycle.info("Check Yo Self GUI terminated cleanly.")
    }

    private func installTerminationSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        for sig in [SIGTERM, SIGINT] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    AppLogger.lifecycle.info("Received termination signal \(sig, privacy: .public); shutting down cleanly.")
                    self?.controller?.shutdown()
                    NSApp.terminate(nil)
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
