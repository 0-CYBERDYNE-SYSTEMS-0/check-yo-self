import Foundation

/// Persisted atomic breadcrumb recording an active Center Stage `.app` override so a `SIGKILL` or crash
/// during capture is reliably recovered back to `.user` on the next launch via `--restore-center-stage`.
public struct CenterStageBreadcrumb: Codable, Equatable, Sendable {
    public let overrideActive: Bool
    public let wasEnabled: Bool
    public let updatedAt: Date

    public init(overrideActive: Bool, wasEnabled: Bool, updatedAt: Date = Date()) {
        self.overrideActive = overrideActive
        self.wasEnabled = wasEnabled
        self.updatedAt = updatedAt
    }
}

public struct CenterStageBreadcrumbStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static var `default`: CenterStageBreadcrumbStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let url = base
            .appendingPathComponent("check-yo-self", isDirectory: true)
            .appendingPathComponent("center-stage-override.json", isDirectory: false)
        return CenterStageBreadcrumbStore(fileURL: url)
    }

    @discardableResult
    public func write(_ breadcrumb: CenterStageBreadcrumb) -> Bool {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(breadcrumb)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            AppLogger.worker.error("Failed to write Center Stage breadcrumb: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    public func read() -> CenterStageBreadcrumb? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(CenterStageBreadcrumb.self, from: data)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
