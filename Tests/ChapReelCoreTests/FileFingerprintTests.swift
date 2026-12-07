@testable import ChapReelCore
import Foundation
import Testing

@Suite("FileFingerprint Tests")
struct FileFingerprintTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelFingerprintTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try body(tempDir)
    }

    @Test("Small file fingerprint stability and content difference")
    func smallFileFingerprintStabilityAndDifference() throws {
        try withTempDirectory { tempDir in
            let fileA = tempDir.appendingPathComponent("small_a.mp4")
            let fileB = tempDir.appendingPathComponent("small_b.mp4")

            let dataA = Data(repeating: 0xAB, count: 32_768)
            var dataB = dataA
            dataB[10_000] = 0xCD

            try dataA.write(to: fileA)
            try dataB.write(to: fileB)

            let hashA1 = try FileFingerprint.compute(for: fileA)
            let hashA2 = try FileFingerprint.compute(for: fileA)
            let hashB = try FileFingerprint.compute(for: fileB)

            #expect(hashA1.count == 64)
            #expect(hashA1 == hashA2)
            #expect(hashA1 != hashB)
        }
    }

    @Test("Large file fingerprint stability across rename and copy")
    func largeFileStabilityAcrossRenameAndCopy() throws {
        try withTempDirectory { tempDir in
            let originalURL = tempDir.appendingPathComponent("original.mkv")
            let copiedURL = tempDir.appendingPathComponent("renamed_copy.mkv")

            var payload = Data(count: 300_000)
            for i in payload.indices {
                payload[i] = UInt8(i % 251)
            }
            try payload.write(to: originalURL)
            try FileManager.default.copyItem(at: originalURL, to: copiedURL)

            let originalHash = try FileFingerprint.compute(for: originalURL)
            let copiedHash = try FileFingerprint.compute(for: copiedURL)
            #expect(originalHash == copiedHash)
        }
    }

    @Test("Large file fingerprint detects middle-byte change")
    func largeFileDetectsMiddleByteChange() throws {
        try withTempDirectory { tempDir in
            let baseURL = tempDir.appendingPathComponent("base.mkv")
            let modifiedURL = tempDir.appendingPathComponent("modified.mkv")

            let size = 300_000
            let baseData = Data(repeating: 0x11, count: size)
            var modifiedData = baseData
            modifiedData[size / 2] = 0x99

            try baseData.write(to: baseURL)
            try modifiedData.write(to: modifiedURL)

            let baseHash = try FileFingerprint.compute(for: baseURL)
            let modifiedHash = try FileFingerprint.compute(for: modifiedURL)
            #expect(baseHash != modifiedHash)
        }
    }

    @Test("Large file fingerprint detects size change with identical samples")
    func largeFileDetectsSizeChangeWithIdenticalSamples() throws {
        try withTempDirectory { tempDir in
            let file1 = tempDir.appendingPathComponent("size1.mkv")
            let file2 = tempDir.appendingPathComponent("size2.mkv")

            let data1 = Data(repeating: 0x22, count: 300_000)
            let data2 = Data(repeating: 0x22, count: 300_001)

            try data1.write(to: file1)
            try data2.write(to: file2)

            let hash1 = try FileFingerprint.compute(for: file1)
            let hash2 = try FileFingerprint.compute(for: file2)
            #expect(hash1 != hash2)
        }
    }
}
