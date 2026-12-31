import Foundation

/// Shared timeout, shutdown, and IPC budget constants harmonized between host and worker processes.
/// Invariant: host SIGKILL and exit deadlines strictly exceed the worker's hard `_exit` deadline
/// so the worker always finishes `stopSessionLocked()` and Center Stage restoration first.
public enum WorkerBudgets {
    /// Worker-side burst deadline (starts before `startSessionLocked()`).
    public static let probeWorkerTimeoutSec: TimeInterval = 1.8

    /// Host-side watchdog deadline for a single `--probe` worker (strictly > worker timeout + launch margin).
    public static let probeHostWatchdogSec: TimeInterval = 3.0

    /// Worker-side hard `_exit` fallback if CoreMediaIO wedges `stopRunning()`.
    public static let workerHardExitSec: TimeInterval = 1.0

    /// Host-side grace period before escalating `SIGTERM` to `SIGKILL` during `stop()`.
    public static let hostSigkillSec: TimeInterval = 1.5

    /// Host-side synchronous exit wait during `applicationWillTerminate` / `SIGTERM`.
    public static let hostExitDeadlineSec: TimeInterval = 1.5

    /// Allowed `--interval` bounds for `--stream` mode.
    public static let minStreamIntervalSec: TimeInterval = 0.25
    public static let maxStreamIntervalSec: TimeInterval = 60.0

    /// Maximum bytes allowed for a single NDJSON line from worker stdout before emitting `ipc_overflow`.
    public static let maxIpcLineBytes: Int = 65_536

    /// Grace window after worker termination to prevent CoreMediaIO lag self-detection.
    public static let postStopCMIOGraceSec: TimeInterval = 0.45

    /// Timeout for parent-auth handshake line read on worker stdin FIFO.
    public static let parentAuthTimeoutMs: Int32 = 250
}
