import ChapReelCore
import Darwin
import Foundation

/// Abstraction for storing and retrieving sensitive credentials (e.g., LLM API keys).
public protocol SecretStore: Sendable {
    func saveSecret(_ secret: String, forAccount account: String) async throws
    func readSecret(forAccount account: String) async throws -> String?
    func deleteSecret(forAccount account: String) async throws
}

/// Errors raised by `FileSecretStore`.
public enum SecretStoreError: Error, LocalizedError, Equatable, Sendable {
    case ioFailed(String)
    case corruptedData(String)

    public var errorDescription: String? {
        switch self {
        case .ioFailed(let detail):
            return "Secret storage I/O failed: \(detail)"
        case .corruptedData(let detail):
            return "Secret storage data is corrupted: \(detail)"
        }
    }
}

/// Local file-backed implementation of `SecretStore` using `0600` (user-only) permissions.
/// API keys are never saved in SQLite or `UserDefaults`.
public actor FileSecretStore: SecretStore {
    private let fileURL: URL

    public static var defaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("ChapReel", isDirectory: true)
            .appendingPathComponent("secrets.json", isDirectory: false)
    }

    public static func accountName(for kind: LLMProviderKind) -> String {
        "provider.\(kind.rawValue)"
    }

    public init(fileURL: URL = FileSecretStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public func readSecret(forAccount account: String) async throws -> String? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        let secrets = try loadSecrets()
        return secrets[account]
    }

    public func saveSecret(_ secret: String, forAccount account: String) async throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try await deleteSecret(forAccount: account)
            return
        }

        var secrets = FileManager.default.fileExists(atPath: fileURL.path) ? try loadSecrets() : [:]
        secrets[account] = trimmed
        try writeSecretsAtomically(secrets)
        AppLog.ai.info("Saved API secret for account=\(account)")
    }

    public func deleteSecret(forAccount account: String) async throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return
        }

        var secrets = try loadSecrets()
        guard secrets.removeValue(forKey: account) != nil else {
            return
        }

        if secrets.isEmpty {
            do {
                try FileManager.default.removeItem(at: fileURL)
                AppLog.ai.info("Deleted API secret for account=\(account) (removed empty store)")
            } catch CocoaError.fileNoSuchFile {
                return
            } catch {
                AppLog.ai.error("Failed to remove empty secret store: \(AppLog.truncate(error.localizedDescription))")
                throw SecretStoreError.ioFailed(error.localizedDescription)
            }
            return
        }

        try writeSecretsAtomically(secrets)
        AppLog.ai.info("Deleted API secret for account=\(account)")
    }

    private func loadSecrets() throws -> [String: String] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            AppLog.ai.error("Failed to read secret store: \(AppLog.truncate(error.localizedDescription))")
            throw SecretStoreError.ioFailed(error.localizedDescription)
        }

        if data.isEmpty {
            return [:]
        }

        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            AppLog.ai.error("Secret store JSON corrupted: \(AppLog.truncate(error.localizedDescription))")
            throw SecretStoreError.corruptedData(error.localizedDescription)
        }
    }

    private func writeSecretsAtomically(_ secrets: [String: String]) throws {
        let parentDir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw SecretStoreError.ioFailed(error.localizedDescription)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data: Data
        do {
            data = try encoder.encode(secrets)
        } catch {
            throw SecretStoreError.ioFailed(error.localizedDescription)
        }

        let tmpURL = parentDir.appendingPathComponent(".secrets.\(UUID().uuidString).tmp", isDirectory: false)
        let tmpPath = tmpURL.path
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw SecretStoreError.ioFailed(Self.posixError("open", errno))
        }

        var fdOpen = true
        var renamed = false
        defer {
            if fdOpen {
                _ = Darwin.close(fd)
            }
            if !renamed {
                _ = Darwin.unlink(tmpPath)
            }
        }

        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw SecretStoreError.ioFailed(Self.posixError("fchmod", errno))
        }

        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < buffer.count {
                let result = Darwin.write(fd, base.advanced(by: totalWritten), buffer.count - totalWritten)
                if result < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw SecretStoreError.ioFailed(Self.posixError("write", errno))
                }
                if result == 0 {
                    throw SecretStoreError.ioFailed("write returned 0 bytes")
                }
                totalWritten += result
            }
        }

        guard Darwin.fsync(fd) == 0 else {
            throw SecretStoreError.ioFailed(Self.posixError("fsync", errno))
        }

        fdOpen = false
        guard Darwin.close(fd) == 0 else {
            throw SecretStoreError.ioFailed(Self.posixError("close", errno))
        }

        guard Darwin.rename(tmpPath, fileURL.path) == 0 else {
            throw SecretStoreError.ioFailed(Self.posixError("rename", errno))
        }
        renamed = true
    }

    private static func posixError(_ operation: String, _ code: Int32) -> String {
        "\(operation) failed: \(String(cString: Darwin.strerror(code))) (\(code))"
    }
}

/// Thread-safe in-memory secret store for headless tests.
public actor InMemorySecretStore: SecretStore {
    private var storage: [String: String]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func saveSecret(_ secret: String, forAccount account: String) async throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            storage.removeValue(forKey: account)
        } else {
            storage[account] = trimmed
        }
    }

    public func readSecret(forAccount account: String) async throws -> String? {
        storage[account]
    }

    public func deleteSecret(forAccount account: String) async throws {
        storage.removeValue(forKey: account)
    }
}
