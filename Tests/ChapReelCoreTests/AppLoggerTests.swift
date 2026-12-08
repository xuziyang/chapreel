@testable import ChapReelCore
import Foundation
import Testing

@Suite("AppLogger & RotatingFileLogSink")
struct AppLoggerTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("ChapReelLoggerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await body(tempDir)
    }

    @Test("AppLogLevel ordering, labels, and name parsing")
    func logLevelOrderingAndParsing() {
        #expect(AppLogLevel.debug < .info)
        #expect(AppLogLevel.info < .warning)
        #expect(AppLogLevel.warning < .error)

        #expect(AppLogLevel.debug.label == "DEBUG")
        #expect(AppLogLevel.info.label == "INFO")
        #expect(AppLogLevel.warning.label == "WARN")
        #expect(AppLogLevel.error.label == "ERROR")

        #expect(AppLogLevel(name: "debug") == .debug)
        #expect(AppLogLevel(name: " INFO ") == .info)
        #expect(AppLogLevel(name: "warn") == .warning)
        #expect(AppLogLevel(name: "WARNING") == .warning)
        #expect(AppLogLevel(name: "Error") == .error)
        #expect(AppLogLevel(name: "verbose") == nil)
    }

    @Test("AppLog.truncate collapses whitespace and caps length")
    func truncateBehavior() {
        #expect(AppLog.truncate("  hello \n\t world  ", limit: 50) == "hello world")
        #expect(AppLog.truncate("abcdefghij", limit: 5) == "abcde…")
        #expect(AppLog.truncate("abc", limit: 0) == "")
    }

    @Test("RotatingFileLogSink filters levels, toggles dynamically, sanitizes newlines, and enforces 0600 permissions")
    func sinkFilteringSanitizationAndPermissions() async throws {
        try await withTempDirectory { dir in
            let logURL = dir.appendingPathComponent("chapreel.log")
            let sink = RotatingFileLogSink(fileURL: logURL, minimumLevel: .info, maxFileBytes: 64 * 1024, maxBackupFiles: 2)

            sink.write(timestamp: Date(), level: .debug, category: .player, message: "hidden-debug")
            sink.write(timestamp: Date(), level: .info, category: .app, message: "line1\nline2\r\nline3")
            sink.setMinimumLevel(.debug)
            sink.write(timestamp: Date(), level: .debug, category: .ai, message: "visible-debug")
            sink.write(timestamp: Date(), level: .warning, category: .asr, message: "warn-msg")
            sink.write(timestamp: Date(), level: .error, category: .database, message: "err-msg")
            sink.flush()

            let contents = try String(contentsOf: logURL, encoding: .utf8)
            let lines = contents.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            #expect(lines.count == 4)
            #expect(!contents.contains("hidden-debug"))
            #expect(lines[0].contains("[INFO] [app] line1 line2 line3"))
            #expect(lines[1].contains("[DEBUG] [ai] visible-debug"))
            #expect(lines[2].contains("[WARN] [asr] warn-msg"))
            #expect(lines[3].contains("[ERROR] [database] err-msg"))

            let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
            let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
            #expect(posix == 0o600)
        }
    }

    @Test("RotatingFileLogSink rotates bounded backups")
    func sinkRotationBounds() async throws {
        try await withTempDirectory { dir in
            let logURL = dir.appendingPathComponent("chapreel.log")
            let sink = RotatingFileLogSink(fileURL: logURL, minimumLevel: .info, maxFileBytes: 180, maxBackupFiles: 2)

            for index in 0..<25 {
                sink.write(
                    timestamp: Date(),
                    level: .info,
                    category: .jobs,
                    message: "rotation-entry-\(index)-\(String(repeating: "x", count: 40))"
                )
            }
            sink.flush()

            #expect(FileManager.default.fileExists(atPath: logURL.path))
            #expect(FileManager.default.fileExists(atPath: sink.backupURL(index: 1).path))
            #expect(FileManager.default.fileExists(atPath: sink.backupURL(index: 2).path))
            #expect(!FileManager.default.fileExists(atPath: sink.backupURL(index: 3).path))

            let currentAttrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
            let currentSize = (currentAttrs[.size] as? NSNumber)?.intValue ?? Int.max
            #expect(currentSize <= 180)
        }
    }

    @Test("RotatingFileLogSink handles concurrent writes without corruption")
    func sinkConcurrentWrites() async throws {
        try await withTempDirectory { dir in
            let logURL = dir.appendingPathComponent("chapreel.log")
            let sink = RotatingFileLogSink(fileURL: logURL, minimumLevel: .debug, maxFileBytes: 512 * 1024, maxBackupFiles: 1)

            let taskCount = 8
            let writesPerTask = 25
            await withTaskGroup(of: Void.self) { group in
                for t in 0..<taskCount {
                    group.addTask {
                        for i in 0..<writesPerTask {
                            sink.write(timestamp: Date(), level: .info, category: .library, message: "worker-\(t)-seq-\(i)")
                        }
                    }
                }
            }
            sink.flush()

            let contents = try String(contentsOf: logURL, encoding: .utf8)
            let lines = contents.split(separator: "\n", omittingEmptySubsequences: true)
            #expect(lines.count == taskCount * writesPerTask)
            for line in lines {
                #expect(line.contains("[INFO] [library] worker-"))
            }
        }
    }
}

@Suite("AppLog Global Wiring", .serialized)
struct AppLogGlobalWiringTests {
    @Test("AppLog routes enabled file logging across categories and cleans up on disable")
    func globalFileLoggingLifecycle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("ChapReelGlobalLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            AppLog.disableFileLogging()
            try? FileManager.default.removeItem(at: tempDir)
        }

        let logURL = tempDir.appendingPathComponent("chapreel.log")
        AppLog.configureFileLogging(fileURL: logURL, minimumLevel: .info, maxFileBytes: 64 * 1024, maxBackupFiles: 1)

        AppLog.player.debug("ignored-player-debug")
        AppLog.player.info("player-ready")
        AppLog.setFileMinimumLevel(.debug)
        AppLog.ai.debug("ai-debug-enabled")
        AppLog.flush()

        let contents = try String(contentsOf: logURL, encoding: .utf8)
        #expect(!contents.contains("ignored-player-debug"))
        #expect(contents.contains("[INFO] [player] player-ready"))
        #expect(contents.contains("[DEBUG] [ai] ai-debug-enabled"))

        AppLog.disableFileLogging()
        AppLog.app.info("after-disable")
        AppLog.flush()

        let finalContents = try String(contentsOf: logURL, encoding: .utf8)
        #expect(!finalContents.contains("after-disable"))
    }
}
