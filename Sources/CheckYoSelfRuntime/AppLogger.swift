import CheckYoSelfCore
import Foundation
import OSLog

/// Structured Apple unified logging (`os.Logger`) categories for Check Yo Self.
/// Never logs camera pixels, raw image data, or user-home directory paths.
public enum AppLogger {
    public static let subsystem = "com.checkyoself.app"

    public static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
    public static let worker = Logger(subsystem: subsystem, category: "worker")
    public static let gates = Logger(subsystem: subsystem, category: "gates")
    public static let ui = Logger(subsystem: subsystem, category: "ui")

    /// Replaces macOS home-directory paths with `<home>` before logging or exporting diagnostics.
    public static func redactPaths(_ input: String) -> String {
        let homePrefix = "/" + "Users/"
        guard input.contains(homePrefix) else { return input }
        let pattern = homePrefix + #"[^/\s"'`<>|;:,)]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return input.replacingOccurrences(of: homePrefix, with: "<home>/")
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: "<home>")
    }
}

/// Thread-safe bounded ring buffer capturing the latest worker `stderr` tail (default 4 KiB)
/// so crashes and AVFoundation/CMIO errors surface in `os.Logger` and `Copy Diagnostics`.
public final class StderrRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var storage = Data()

    public init(capacity: Int = 4096) {
        self.capacity = max(256, capacity)
    }

    public func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        storage.append(data)
        if storage.count > capacity {
            storage.removeFirst(storage.count - capacity)
        }
    }

    public func append(_ text: String) {
        append(Data(text.utf8))
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll(keepingCapacity: false)
    }

    public var byteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    /// Returns a UTF-8 safe, path-redacted snapshot of the captured tail.
    public func redactedString() -> String {
        lock.lock()
        let copy = storage
        lock.unlock()
        guard !copy.isEmpty else { return "" }
        let raw = String(decoding: copy, as: UTF8.self)
        return AppLogger.redactPaths(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Snapshot metadata assembled into user-initiated `Copy Diagnostics` output.
public struct DiagnosticsSnapshot: Sendable {
    public let appVersion: String
    public let appBuild: String
    public let osVersion: String
    public let hardwareModel: String
    public let scheduleLabel: String
    public let sensitivityLabel: String
    public let holdLabel: String
    public let alertStyleLabel: String
    public let stateSummary: String
    public let cameraAuthSummary: String
    public let lastWorkerStderr: String
    public let traces: [DecisionTraceEntry]
    public let generatedAt: Date

    public init(
        appVersion: String,
        appBuild: String,
        osVersion: String,
        hardwareModel: String,
        scheduleLabel: String,
        sensitivityLabel: String,
        holdLabel: String,
        alertStyleLabel: String,
        stateSummary: String,
        cameraAuthSummary: String,
        lastWorkerStderr: String,
        traces: [DecisionTraceEntry],
        generatedAt: Date = Date()
    ) {
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.osVersion = osVersion
        self.hardwareModel = hardwareModel
        self.scheduleLabel = scheduleLabel
        self.sensitivityLabel = sensitivityLabel
        self.holdLabel = holdLabel
        self.alertStyleLabel = alertStyleLabel
        self.stateSummary = stateSummary
        self.cameraAuthSummary = cameraAuthSummary
        self.lastWorkerStderr = lastWorkerStderr
        self.traces = traces
        self.generatedAt = generatedAt
    }
}


public enum DiagnosticsFormatter {
    public static func format(_ snapshot: DiagnosticsSnapshot) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm:ss.S"

        var lines: [String] = []
        lines.append("=== Check Yo Self Diagnostics ===")
        lines.append("App: Check Yo Self \(snapshot.appVersion) (\(snapshot.appBuild))")
        lines.append("Generated: \(iso.string(from: snapshot.generatedAt))")
        lines.append("OS: \(AppLogger.redactPaths(snapshot.osVersion))")
        lines.append("Model: \(AppLogger.redactPaths(snapshot.hardwareModel))")
        lines.append("Config: \(snapshot.scheduleLabel) | Sensitivity: \(snapshot.sensitivityLabel) | Hold: \(snapshot.holdLabel) | Alert: \(snapshot.alertStyleLabel)")
        lines.append("State: \(AppLogger.redactPaths(snapshot.stateSummary)) | Camera Auth: \(snapshot.cameraAuthSummary)")

        let cleanStderr = AppLogger.redactPaths(snapshot.lastWorkerStderr).trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanStderr.isEmpty {
            lines.append("")
            lines.append("--- Last Worker Stderr ---")
            lines.append(cleanStderr)
        }

        lines.append("")
        lines.append("--- Decision Traces (\(snapshot.traces.count)) ---")
        if snapshot.traces.isEmpty {
            lines.append("(none)")
        } else {
            for entry in snapshot.traces {
                let ts = timeFormatter.string(from: entry.timestamp)
                let cleanMsg = AppLogger.redactPaths(entry.message)
                lines.append("\(ts) [\(entry.tag)] \(cleanMsg)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
