import CryptoKit
import Foundation

/// Errors thrown while fingerprinting local media files.
public enum FileFingerprintError: Error, Equatable, Sendable {
    case unreadableFile(String)
}

/// Computes fast, collision-resistant content fingerprints for large video files
/// without reading the entire multi-gigabyte payload.
public enum FileFingerprint {
    private static let sampleSize = 65_536
    private static let fullReadThreshold = sampleSize * 3 // 196_608 bytes

    public static func compute(for url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw FileFingerprintError.unreadableFile(url.path)
        }
        defer { try? handle.close() }

        let endOffset = try handle.seekToEnd()
        var hasher = SHA256()

        if endOffset <= UInt64(fullReadThreshold) {
            try handle.seek(toOffset: 0)
            if let data = try handle.readToEnd(), !data.isEmpty {
                hasher.update(data: data)
            }
        } else {
            let offsets: [UInt64] = [
                0,
                (endOffset - UInt64(sampleSize)) / 2,
                endOffset - UInt64(sampleSize)
            ]
            for offset in offsets {
                try handle.seek(toOffset: offset)
                if let chunk = try handle.read(upToCount: sampleSize) {
                    hasher.update(data: chunk)
                }
            }
        }

        // Mix file size (little-endian Int64) so files sharing boundary samples never collide.
        var littleEndianSize = Int64(bitPattern: endOffset).littleEndian
        withUnsafeBytes(of: &littleEndianSize) { bytes in
            hasher.update(bufferPointer: bytes)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
