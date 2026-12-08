import Darwin
import Foundation
import os

/// Severity levels for ChapReel unified and rotating file logging.
public enum AppLogLevel: Int, Comparable, CaseIterable, Sendable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    public static func < (lhs: AppLogLevel, rhs: AppLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }

    public init?(name: String) {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "debug": self = .debug
        case "info": self = .info
        case "warn", "warning": self = .warning
        case "error": self = .error
        default: return nil
        }
    }
}

/// Functional subsystem categories for ChapReel logs.
public enum AppLogCategory: String, CaseIterable, Sendable {
    case app
    case database
    case library
    case player
    case asr
    case ai
    case jobs
    case subtitles
}

/// Thread-safe rotating plain-text file sink with user-only (`0600`) permissions.
internal final class RotatingFileLogSink: @unchecked Sendable {
    let fileURL: URL
    let maxFileBytes: Int
    let maxBackupFiles: Int

    private let levelLock = NSLock()
    private var _minimumLevel: AppLogLevel
    private let queue = DispatchQueue(label: "com.chapreel.logger.file", qos: .utility)
    private let timestampFormatter: DateFormatter

    init(
        fileURL: URL,
        minimumLevel: AppLogLevel,
        maxFileBytes: Int = 5 * 1024 * 1024,
        maxBackupFiles: Int = 3
    ) {
        self.fileURL = fileURL
        self._minimumLevel = minimumLevel
        self.maxFileBytes = max(1, maxFileBytes)
        self.maxBackupFiles = max(0, maxBackupFiles)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        self.timestampFormatter = formatter
    }

    var minimumLevel: AppLogLevel {
        levelLock.withLock { _minimumLevel }
    }

    func setMinimumLevel(_ level: AppLogLevel) {
        levelLock.withLock { _minimumLevel = level }
    }

    func write(timestamp: Date, level: AppLogLevel, category: AppLogCategory, message: String) {
        guard level >= minimumLevel else { return }
        queue.async { [self] in
            self.writeOnQueue(timestamp: timestamp, level: level, category: category, message: message)
        }
    }

    func flush() {
        queue.sync {}
    }

    private func writeOnQueue(timestamp: Date, level: AppLogLevel, category: AppLogCategory, message: String) {
        let sanitized = message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let ts = timestampFormatter.string(from: timestamp)
        let line = "\(ts) [\(level.label)] [\(category.rawValue)] \(sanitized)\n"
        guard let data = line.data(using: .utf8), !data.isEmpty else { return }

        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return
        }

        rotateIfNeeded(incomingBytes: data.count)

        let fd = Darwin.open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fchmod(fd, mode_t(0o600))

        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if written == 0 { break }
                offset += written
            }
        }
    }

    private func rotateIfNeeded(incomingBytes: Int) {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let sizeNumber = attrs[.size] as? NSNumber else {
            return
        }
        let currentSize = sizeNumber.intValue
        guard currentSize > 0, currentSize + incomingBytes > maxFileBytes else { return }

        if maxBackupFiles == 0 {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }

        let oldest = backupURL(index: maxBackupFiles)
        if FileManager.default.fileExists(atPath: oldest.path) {
            try? FileManager.default.removeItem(at: oldest)
        }

        if maxBackupFiles > 1 {
            for index in stride(from: maxBackupFiles - 1, through: 1, by: -1) {
                let src = backupURL(index: index)
                let dst = backupURL(index: index + 1)
                if FileManager.default.fileExists(atPath: src.path) {
                    if FileManager.default.fileExists(atPath: dst.path) {
                        try? FileManager.default.removeItem(at: dst)
                    }
                    try? FileManager.default.moveItem(at: src, to: dst)
                }
            }
        }

        let firstBackup = backupURL(index: 1)
        if FileManager.default.fileExists(atPath: firstBackup.path) {
            try? FileManager.default.removeItem(at: firstBackup)
        }
        try? FileManager.default.moveItem(at: fileURL, to: firstBackup)
    }

    internal func backupURL(index: Int) -> URL {
        let dir = fileURL.deletingLastPathComponent()
        let ext = fileURL.pathExtension
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let filename = ext.isEmpty ? "\(stem).\(index)" : "\(stem).\(index).\(ext)"
        return dir.appendingPathComponent(filename, isDirectory: false)
    }
}

private final class SinkRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: RotatingFileLogSink?

    func current() -> RotatingFileLogSink? {
        lock.withLock { sink }
    }

    func set(_ newSink: RotatingFileLogSink?) -> RotatingFileLogSink? {
        lock.withLock {
            let previous = sink
            sink = newSink
            return previous
        }
    }
}

/// Category-scoped logger routing entries to Apple Unified Logging (`os.Logger`)
/// and, when enabled by `ChapReelApp`, the rotating `0600` file sink.
public struct AppLogger: Sendable {
    public let category: AppLogCategory
    private let osLogger: Logger

    public init(category: AppLogCategory) {
        self.category = category
        self.osLogger = Logger(subsystem: AppLog.subsystem, category: category.rawValue)
    }

    public func debug(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.debug("\(text, privacy: .public)")
        writeToFileIfEnabled(level: .debug, message: text)
    }

    public func info(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.info("\(text, privacy: .public)")
        writeToFileIfEnabled(level: .info, message: text)
    }

    public func warning(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.warning("\(text, privacy: .public)")
        writeToFileIfEnabled(level: .warning, message: text)
    }

    public func error(_ message: @autoclosure () -> String) {
        let text = message()
        osLogger.error("\(text, privacy: .public)")
        writeToFileIfEnabled(level: .error, message: text)
    }

    private func writeToFileIfEnabled(level: AppLogLevel, message: String) {
        guard let sink = AppLog.currentFileSink(), level >= sink.minimumLevel else { return }
        sink.write(timestamp: Date(), level: level, category: category, message: message)
    }
}

/// Global logging entry points and rotating file sink configuration.
public enum AppLog {
    public static let subsystem = "com.chapreel"

    public static let app = AppLogger(category: .app)
    public static let database = AppLogger(category: .database)
    public static let library = AppLogger(category: .library)
    public static let player = AppLogger(category: .player)
    public static let asr = AppLogger(category: .asr)
    public static let ai = AppLogger(category: .ai)
    public static let jobs = AppLogger(category: .jobs)
    public static let subtitles = AppLogger(category: .subtitles)

    private static let sinkRegistry = SinkRegistry()

    public static var defaultLogDirectory: URL {
        let libraryDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        return libraryDir
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("ChapReel", isDirectory: true)
    }

    public static var defaultLogFileURL: URL {
        defaultLogDirectory.appendingPathComponent("chapreel.log", isDirectory: false)
    }

    internal static func currentFileSink() -> RotatingFileLogSink? {
        sinkRegistry.current()
    }

    public static func configureFileLogging(
        fileURL: URL = defaultLogFileURL,
        minimumLevel: AppLogLevel = .info,
        maxFileBytes: Int = 5 * 1024 * 1024,
        maxBackupFiles: Int = 3
    ) {
        let sink = RotatingFileLogSink(
            fileURL: fileURL,
            minimumLevel: minimumLevel,
            maxFileBytes: maxFileBytes,
            maxBackupFiles: maxBackupFiles
        )
        let previous = sinkRegistry.set(sink)
        previous?.flush()
    }

    public static func setFileMinimumLevel(_ level: AppLogLevel) {
        sinkRegistry.current()?.setMinimumLevel(level)
    }

    public static func disableFileLogging() {
        let previous = sinkRegistry.set(nil)
        previous?.flush()
    }

    public static func flush() {
        sinkRegistry.current()?.flush()
    }

    public static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        let secondsMs = Double(elapsed.components.seconds) * 1_000.0
        let attosecondsMs = Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        return max(0, Int((secondsMs + attosecondsMs).rounded()))
    }

    public static func truncate(_ text: String, limit: Int = 300) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard limit > 0 else { return "" }
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }
}
