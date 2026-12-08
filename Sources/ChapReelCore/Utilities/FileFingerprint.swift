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
    private static let hexAlphabet = Array("0123456789abcdef".utf8)

    public static func compute(for url: URL) throws -> String {
        do {
            let handle = try FileHandle(forReadingFrom: url)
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
                    let chunk = try readExact(from: handle, count: sampleSize)
                    if !chunk.isEmpty {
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
            var hexBytes: [UInt8] = []
            hexBytes.reserveCapacity(64)
            for byte in digest {
                hexBytes.append(hexAlphabet[Int(byte >> 4)])
                hexBytes.append(hexAlphabet[Int(byte & 0x0F)])
            }
            return String(decoding: hexBytes, as: UTF8.self)
        } catch let error as FileFingerprintError {
            throw error
        } catch {
            throw FileFingerprintError.unreadableFile(url.path)
        }
    }

    private static func readExact(from handle: FileHandle, count: Int) throws -> Data {
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                break
            }
            result.append(chunk)
        }
        return result
    }
}
