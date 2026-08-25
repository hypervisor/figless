import Foundation
import os

/// Logging is quiet by default.
///
/// `.error` and above always go to the unified log (visible in Console.app,
/// never on the user's terminal). Everything below is dropped unless
/// `figless.verboseLogging` is on, and even then it goes to a file rather than
/// stderr — a shell integration that writes to stderr is exactly the behaviour
/// this project exists to get rid of.
public enum Log {
    public enum Level: Int, Comparable, Sendable {
        case debug = 0, info, warn, error

        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .debug: return "DEBUG"
            case .info: return "INFO"
            case .warn: return "WARN"
            case .error: return "ERROR"
            }
        }
    }

    nonisolated(unsafe) private static var minimumLevel: Level = .error
    nonisolated(unsafe) private static var fileHandle: FileHandle?
    private static let lock = NSLock()
    private static let osLog = Logger(subsystem: "com.figless.app", category: "figless")

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func configure(verbose: Bool) {
        lock.lock(); defer { lock.unlock() }
        minimumLevel = verbose ? .debug : .error
        if verbose, fileHandle == nil {
            openFileLocked()
        } else if !verbose, let handle = fileHandle {
            try? handle.close()
            fileHandle = nil
        }
    }

    public static var logFileURL: URL {
        Paths.logsDir.appendingPathComponent("figless.log")
    }

    private static func openFileLocked() {
        let url = logFileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        // Cap the log so a long-running app cannot fill the disk.
        if let size = try? handle.seekToEnd(), size > 8 * 1024 * 1024 {
            try? handle.truncate(atOffset: 0)
        }
        fileHandle = handle
    }

    public static func debug(_ message: @autoclosure () -> String) { emit(.debug, message()) }
    public static func info(_ message: @autoclosure () -> String) { emit(.info, message()) }
    public static func warn(_ message: @autoclosure () -> String) { emit(.warn, message()) }
    public static func error(_ message: @autoclosure () -> String) { emit(.error, message()) }

    private static func emit(_ level: Level, _ message: String) {
        lock.lock()
        let threshold = minimumLevel
        lock.unlock()
        guard level >= threshold else { return }

        if level >= .error {
            osLog.error("\(message, privacy: .public)")
        }

        lock.lock()
        defer { lock.unlock() }
        guard let handle = fileHandle else { return }
        let line = "\(formatter.string(from: Date())) \(level.label) \(message)\n"
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
