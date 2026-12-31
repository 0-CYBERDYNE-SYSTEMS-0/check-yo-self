import Darwin
import Foundation
import Security

/// Parsed CLI mode for `check-yo-self`.
public enum AppCLIMode: Equatable, Sendable {
    case gui
    case probe(requireParentAuth: Bool)
    case stream(intervalSec: TimeInterval, requireParentAuth: Bool)
    case restoreCenterStage
    case unregisterLoginItem
}

public enum WorkerCLIError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownFlag(String)
    case missingIntervalValue
    case invalidInterval(String)
    case conflictingModes

    public var description: String {
        switch self {
        case .unknownFlag(let flag):
            return "Unknown CLI flag: \(flag)"
        case .missingIntervalValue:
            return "Missing value for --interval"
        case .invalidInterval(let raw):
            return "Invalid --interval '\(raw)' (must be finite within \(WorkerBudgets.minStreamIntervalSec)...\(WorkerBudgets.maxStreamIntervalSec) seconds)"
        case .conflictingModes:
            return "Conflicting worker mode flags provided"
        }
    }
}

/// Validates worker CLI flags, `--interval` bounds, and builds a minimal allowlisted child environment
/// stripping `DYLD_*` and caller secrets.
public enum WorkerCLIValidator {
    /// Strict environment variable allowlist passed to child `--probe` / `--stream` / `--restore-center-stage` workers.
    public static let allowedEnvironmentKeys: Set<String> = [
        "PATH",
        "HOME",
        "TMPDIR",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "USER",
        "LOGNAME",
        "XPC_FLAGS",
        "XPC_SERVICE_NAME",
        "__CF_USER_TEXT_ENCODING"
    ]

    public static func scrubbedEnvironment(from source: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in source where allowedEnvironmentKeys.contains(key) {
            // Double-guard against any DYLD_* variable ever leaking through.
            guard !key.uppercased().hasPrefix("DYLD_") else { continue }
            result[key] = value
        }
        if result["PATH"] == nil {
            result["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        return result
    }

    /// Parses CLI arguments (excluding argv[0]).
    /// Ignores macOS LaunchServices `-psn_*` and standard Apple/NS defaults flags in GUI mode,
    /// while enforcing a strict allowlist in worker modes.
    public static func parse(arguments: [String]) -> Result<AppCLIMode, WorkerCLIError> {
        let args = Array(arguments.dropFirst())
        if args.isEmpty {
            return .success(.gui)
        }

        // Ignore macOS LaunchServices / AppKit launch arguments when no worker mode flag is present.
        let knownModeFlags: Set<String> = ["--probe", "--stream", "--restore-center-stage", "--unregister-login-item"]
        let hasModeFlag = args.contains(where: { knownModeFlags.contains($0) })
        if !hasModeFlag {
            // Reject unknown `--*` flags explicitly; allow macOS `-psn_*` or `-Apple*`/`-NS*` single-dash args.
            for arg in args {
                if arg.hasPrefix("--") {
                    return .failure(.unknownFlag(arg))
                }
                if arg.hasPrefix("-psn_") || arg.hasPrefix("-Apple") || arg.hasPrefix("-NS") {
                    continue
                }
                return .failure(.unknownFlag(arg))
            }
            return .success(.gui)
        }

        var selectedMode: String?
        var intervalSec: TimeInterval = 0.45
        var requireParentAuth = false
        var idx = 0

        while idx < args.count {
            let flag = args[idx]
            switch flag {
            case "--probe", "--stream", "--restore-center-stage", "--unregister-login-item":
                if selectedMode != nil && selectedMode != flag {
                    return .failure(.conflictingModes)
                }
                selectedMode = flag
                idx += 1

            case "--parent-auth":
                requireParentAuth = true
                idx += 1

            case "--interval":
                guard idx + 1 < args.count else {
                    return .failure(.missingIntervalValue)
                }
                let raw = args[idx + 1]
                guard let parsed = Double(raw),
                      parsed.isFinite,
                      parsed >= WorkerBudgets.minStreamIntervalSec,
                      parsed <= WorkerBudgets.maxStreamIntervalSec else {
                    return .failure(.invalidInterval(raw))
                }
                intervalSec = parsed
                idx += 2

            default:
                return .failure(.unknownFlag(flag))
            }
        }

        switch selectedMode {
        case "--probe":
            return .success(.probe(requireParentAuth: requireParentAuth))
        case "--stream":
            return .success(.stream(intervalSec: intervalSec, requireParentAuth: requireParentAuth))
        case "--restore-center-stage":
            return .success(.restoreCenterStage)
        case "--unregister-login-item":
            return .success(.unregisterLoginItem)
        default:
            return .success(.gui)
        }
    }
}

/// Parent-authentication boundary preventing confused-deputy LaunchServices or third-party CLI camera grabs:
/// verifies (1) `getppid() != 1`, (2) `STDIN_FILENO` is a pipe (`S_ISFIFO`), (3) parent process code signature
/// matches our own executable's CDHash/validity via `SecCodeCopyGuestWithAttributes`, and (4) a 256-bit CSPRNG
/// handshake line arrives over the stdin FIFO within `250ms`.
public enum WorkerParentAuth {
    public enum FailureReason: String, Error, Equatable, Sendable {
        case reparentedToLaunchd
        case stdinNotPipe
        case parentIdentityMismatch
        case handshakeTimeoutOrMalformed
    }

    public struct Environment: Sendable {
        public let getParentPID: @Sendable () -> pid_t
        public let isStdinFIFO: @Sendable () -> Bool
        public let verifyParentCodeMatchesSelf: @Sendable (pid_t) -> Bool
        public let readHandshakeLine: @Sendable (Int32) -> String?

        public init(
            getParentPID: @escaping @Sendable () -> pid_t,
            isStdinFIFO: @escaping @Sendable () -> Bool,
            verifyParentCodeMatchesSelf: @escaping @Sendable (pid_t) -> Bool,
            readHandshakeLine: @escaping @Sendable (Int32) -> String?
        ) {
            self.getParentPID = getParentPID
            self.isStdinFIFO = isStdinFIFO
            self.verifyParentCodeMatchesSelf = verifyParentCodeMatchesSelf
            self.readHandshakeLine = readHandshakeLine
        }

        public static let live = Environment(
            getParentPID: { Darwin.getppid() },
            isStdinFIFO: {
                var st = stat()
                guard Darwin.fstat(STDIN_FILENO, &st) == 0 else { return false }
                return (st.st_mode & S_IFMT) == S_IFIFO
            },
            verifyParentCodeMatchesSelf: { ppid in
                WorkerParentAuth.liveParentCodeMatchesSelf(ppid: ppid)
            },
            readHandshakeLine: { timeoutMs in
                WorkerParentAuth.readLineFromStdin(timeoutMs: timeoutMs)
            }
        )
    }

    /// Generates a 256-bit CSPRNG hex token using `SecRandomCopyBytes` (zero secrets in `argv` or `env`).
    public static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func formatHandshakeLine(token: String) -> String {
        "AUTH \(token)\n"
    }

    public static func isValidHandshakeLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("AUTH ") else { return false }
        let token = trimmed.dropFirst(5)
        guard token.count == 64 else { return false }
        return token.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
    }

    public static func verify(
        env: Environment = .live,
        timeoutMs: Int32 = WorkerBudgets.parentAuthTimeoutMs
    ) -> Result<Void, FailureReason> {
        let ppid = env.getParentPID()
        guard ppid > 1 else {
            return .failure(.reparentedToLaunchd)
        }
        guard env.isStdinFIFO() else {
            return .failure(.stdinNotPipe)
        }
        guard env.verifyParentCodeMatchesSelf(ppid) else {
            return .failure(.parentIdentityMismatch)
        }
        guard let line = env.readHandshakeLine(timeoutMs), isValidHandshakeLine(line) else {
            return .failure(.handshakeTimeoutOrMalformed)
        }
        return .success(())
    }

    private static func liveParentCodeMatchesSelf(ppid: pid_t) -> Bool {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else {
            return false
        }

        var parentCode: SecCode?
        let attrs = [kSecGuestAttributePid as String: NSNumber(value: ppid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &parentCode) == errSecSuccess, let parentCode else {
            return false
        }

        var selfStatic: SecStaticCode?
        var parentStatic: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &selfStatic) == errSecSuccess,
              SecCodeCopyStaticCode(parentCode, [], &parentStatic) == errSecSuccess,
              let selfStatic, let parentStatic else {
            return false
        }

        var selfInfoCF: CFDictionary?
        var parentInfoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(selfStatic, infoFlags, &selfInfoCF) == errSecSuccess,
              SecCodeCopySigningInformation(parentStatic, infoFlags, &parentInfoCF) == errSecSuccess,
              let selfInfo = selfInfoCF as? [String: Any],
              let parentInfo = parentInfoCF as? [String: Any] else {
            return false
        }

        if let selfUnique = selfInfo[kSecCodeInfoUnique as String] as? Data,
           let parentUnique = parentInfo[kSecCodeInfoUnique as String] as? Data,
           !selfUnique.isEmpty {
            return selfUnique == parentUnique
        }

        // Fallback if binary is unsigned during local dev testing: match canonical path.
        if let selfURL = selfInfo[kSecCodeInfoMainExecutable as String] as? URL,
           let parentURL = parentInfo[kSecCodeInfoMainExecutable as String] as? URL {
            return selfURL.standardizedFileURL == parentURL.standardizedFileURL
        }
        return false
    }

    private static func readLineFromStdin(timeoutMs: Int32) -> String? {
        var collected = Data()
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var byte: UInt8 = 0

        while collected.count < 128 {
            let remainingMs = Int32(max(0, ceil(deadline.timeIntervalSinceNow * 1000.0)))
            if remainingMs <= 0 {
                return nil
            }
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if ready == 0 {
                return nil
            }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(STDIN_FILENO, &byte, 1)
                if n == 1 {
                    if byte == UInt8(ascii: "\n") {
                        return String(data: collected, encoding: .utf8)
                    }
                    collected.append(byte)
                } else if n < 0 && (errno == EINTR || errno == EAGAIN) {
                    continue
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        return nil
    }
}
