@testable import ChapReelASR
@testable import ChapReelCore
import Foundation
import Testing

@Suite("FFmpegAudioExtractor Tests")
struct AudioExtractorTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelAudioTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await body(tempDir)
    }

    private func runFFmpeg(ffmpegPath: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    @Test("Extract 16kHz mono 16-bit PCM WAV from MKV and WebM containers")
    func extractFromMKVAndWebM() async throws {
        guard let ffmpeg = FFmpegAudioExtractor.locateFFmpeg() else { return }

        try await withTempDirectory { tempDir in
            let mkvURL = tempDir.appendingPathComponent("sample.mkv")
            let webmURL = tempDir.appendingPathComponent("sample.webm")

            try runFFmpeg(ffmpegPath: ffmpeg, arguments: [
                "-y",
                "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=15:duration=2",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-c:v", "libx264", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-shortest", mkvURL.path
            ])

            try runFFmpeg(ffmpegPath: ffmpeg, arguments: [
                "-y",
                "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=15:duration=2",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-c:v", "libvpx", "-pix_fmt", "yuv420p",
                "-c:a", "libopus", "-shortest", webmURL.path
            ])

            let extractor = FFmpegAudioExtractor(ffmpegPath: ffmpeg)
            for (index, inputURL) in [mkvURL, webmURL].enumerated() {
                let wavURL = tempDir.appendingPathComponent("out_\(index).wav")
                try await extractor.extractAudioToWAV(
                    videoURL: inputURL,
                    durationMs: 2_000,
                    outputURL: wavURL
                ) { _ in }

                let wavData = try Data(contentsOf: wavURL)
                #expect(wavData.count >= 44)
                #expect(String(data: wavData.subdata(in: 0..<4), encoding: .ascii) == "RIFF")
                #expect(String(data: wavData.subdata(in: 8..<12), encoding: .ascii) == "WAVE")
                #expect(String(data: wavData.subdata(in: 12..<16), encoding: .ascii) == "fmt ")

                let audioFormat = readUInt16LE(wavData, offset: 20)
                let channels = readUInt16LE(wavData, offset: 22)
                let sampleRate = readUInt32LE(wavData, offset: 24)
                let bitsPerSample = readUInt16LE(wavData, offset: 34)

                #expect(audioFormat == 1) // PCM
                #expect(channels == 1)
                #expect(sampleRate == 16_000)
                #expect(bitsPerSample == 16)
            }
        }
    }

    @Test("Video-only MP4 without audio stream throws noAudioStream")
    func silentVideoThrowsNoAudioStream() async throws {
        guard let ffmpeg = FFmpegAudioExtractor.locateFFmpeg() else { return }

        try await withTempDirectory { tempDir in
            let silentMP4 = tempDir.appendingPathComponent("silent.mp4")
            let outputWAV = tempDir.appendingPathComponent("silent.wav")

            try runFFmpeg(ffmpegPath: ffmpeg, arguments: [
                "-y",
                "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=15:duration=1",
                "-c:v", "libx264", "-pix_fmt", "yuv420p",
                silentMP4.path
            ])

            let extractor = FFmpegAudioExtractor(ffmpegPath: ffmpeg)
            await #expect(throws: AudioExtractionError.noAudioStream) {
                try await extractor.extractAudioToWAV(
                    videoURL: silentMP4,
                    durationMs: 1_000,
                    outputURL: outputWAV
                ) { _ in }
            }
            #expect(!FileManager.default.fileExists(atPath: outputWAV.path))
        }
    }

    @Test("Cancelling extraction task throws cancelled and cleans partial WAV")
    func cancelExtractionRemovesPartialOutput() async throws {
        guard let ffmpeg = FFmpegAudioExtractor.locateFFmpeg() else { return }

        try await withTempDirectory { tempDir in
            let longMKV = tempDir.appendingPathComponent("long.mkv")
            let outputWAV = tempDir.appendingPathComponent("cancelled.wav")

            try runFFmpeg(ffmpegPath: ffmpeg, arguments: [
                "-y",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=20",
                "-c:a", "aac",
                longMKV.path
            ])

            let extractor = FFmpegAudioExtractor(ffmpegPath: ffmpeg)
            let task = Task {
                try await extractor.extractAudioToWAV(
                    videoURL: longMKV,
                    durationMs: 20_000,
                    outputURL: outputWAV
                ) { _ in }
            }

            // Cancel immediately after launch to verify cancellation cleanup.
            task.cancel()

            await #expect(throws: AudioExtractionError.cancelled) {
                try await task.value
            }
            #expect(!FileManager.default.fileExists(atPath: outputWAV.path))
        }
    }
}
