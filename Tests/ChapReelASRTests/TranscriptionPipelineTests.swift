@testable import ChapReelASR
@testable import ChapReelCore
@testable import ChapReelPersistence
@testable import ChapReelPlayer
import Foundation
import Testing

private actor MockASRState {
    var invocationCount = 0
    var delayMs: UInt64 = 0
    var cuesToReturn: [SubtitleCueDraft] = []

    init(cues: [SubtitleCueDraft], delayMs: UInt64 = 0) {
        self.cuesToReturn = cues
        self.delayMs = delayMs
    }

    func recordInvocation() -> Int {
        invocationCount += 1
        return invocationCount
    }
}

private final class MockASREngine: ASREngine, Sendable {
    let engineId = "mock-asr"
    let state: MockASRState

    init(cues: [SubtitleCueDraft], delayMs: UInt64 = 0) {
        self.state = MockASRState(cues: cues, delayMs: delayMs)
    }

    func transcribe(
        audioURL: URL,
        language: String?,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [SubtitleCueDraft] {
        _ = await state.recordInvocation()
        onProgress(0.3, "Mock 识别中")
        let delay = await state.delayMs
        if delay > 0 {
            try await Task.sleep(for: .milliseconds(delay))
        }
        try Task.checkCancellation()
        onProgress(1.0, "Mock 完成")
        return await state.cuesToReturn
    }
}

@Suite("TranscriptionPipeline Tests")
struct TranscriptionPipelineTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await body(tempDir)
    }

    private func generateSampleMKV(ffmpegPath: String, at outputURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=15:duration=2",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest",
            outputURL.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test("Pipeline transcribes once, caches across rename, and supports forceRegenerate")
    func cacheHitAcrossRenameAndForceRegenerate() async throws {
        guard let ffmpeg = FFmpegAudioExtractor.locateFFmpeg() else { return }

        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let videoRepo = GRDBVideoRepository(database: db)
            let subRepo = GRDBSubtitleRepository(database: db)
            let importService = MediaImportService(videoRepository: videoRepo)

            let videoURL = tempDir.appendingPathComponent("lecture.mkv")
            try generateSampleMKV(ffmpegPath: ffmpeg, at: videoURL)
            let imported = try await importService.importVideo(url: videoURL)

            let audioTempDir = tempDir.appendingPathComponent("wav_tmp", isDirectory: true)
            let mockASR = MockASREngine(cues: [
                SubtitleCueDraft(startMs: 0, endMs: 1_000, text: "Welcome to ChapReel"),
                SubtitleCueDraft(startMs: 1_000, endMs: 2_000, text: "Local ASR works offline")
            ])

            let pipeline = TranscriptionPipeline(
                audioExtractor: FFmpegAudioExtractor(ffmpegPath: ffmpeg),
                asrEngine: mockASR,
                subtitleRepository: subRepo,
                tempDirectory: audioTempDir
            )

            // 1. First run extracts WAV, invokes ASR once, persists cues, cleans up WAV.
            let first = try await pipeline.run(
                video: imported,
                videoURL: videoURL,
                options: ASROptions(modelPreset: .small, languageHint: "en"),
                modelLabel: "WhisperKit small"
            ) { _, _ in }

            #expect(!first.fromCache)
            #expect(first.cues.count == 2)
            #expect(await mockASR.state.invocationCount == 1)
            let leftoverTempFiles = (try? FileManager.default.contentsOfDirectory(atPath: audioTempDir.path)) ?? []
            #expect(leftoverTempFiles.isEmpty)

            // 2. Rename file, re-import via MediaImportService, and verify cache hit without invoking ASR.
            let renamedURL = tempDir.appendingPathComponent("lecture_renamed.mkv")
            try FileManager.default.moveItem(at: videoURL, to: renamedURL)
            let reimported = try await importService.importVideo(url: renamedURL)
            #expect(reimported.id == imported.id)

            let second = try await pipeline.run(
                video: reimported,
                videoURL: renamedURL,
                options: ASROptions(modelPreset: .small, languageHint: "en"),
                modelLabel: "WhisperKit small"
            ) { _, _ in }

            #expect(second.fromCache)
            #expect(second.track.id == first.track.id)
            #expect(second.cues.count == 2)
            #expect(await mockASR.state.invocationCount == 1)

            // 3. Force regeneration invokes ASR again and switches active track.
            let third = try await pipeline.run(
                video: reimported,
                videoURL: renamedURL,
                options: ASROptions(modelPreset: .base, languageHint: "en"),
                modelLabel: "WhisperKit base",
                forceRegenerate: true
            ) { _, _ in }

            #expect(!third.fromCache)
            #expect(third.track.id != first.track.id)
            #expect(await mockASR.state.invocationCount == 2)
            let activeTrack = try await subRepo.fetchActiveTrack(videoId: reimported.id)
            #expect(activeTrack?.id == third.track.id)
        }
    }

    @Test("Cancelling mid-ASR cleans temp WAV and leaves no partial track")
    func cancelMidASRCleansTempAndLeavesNoTrack() async throws {
        guard let ffmpeg = FFmpegAudioExtractor.locateFFmpeg() else { return }

        try await withTempDirectory { tempDir in
            let db = try AppDatabase.inMemory()
            let videoRepo = GRDBVideoRepository(database: db)
            let subRepo = GRDBSubtitleRepository(database: db)
            let importService = MediaImportService(videoRepository: videoRepo)

            let videoURL = tempDir.appendingPathComponent("cancel_asr.mkv")
            try generateSampleMKV(ffmpegPath: ffmpeg, at: videoURL)
            let imported = try await importService.importVideo(url: videoURL)

            let audioTempDir = tempDir.appendingPathComponent("wav_tmp", isDirectory: true)
            let mockASR = MockASREngine(
                cues: [SubtitleCueDraft(startMs: 0, endMs: 1_000, text: "Should not persist")],
                delayMs: 400
            )
            let pipeline = TranscriptionPipeline(
                audioExtractor: FFmpegAudioExtractor(ffmpegPath: ffmpeg),
                asrEngine: mockASR,
                subtitleRepository: subRepo,
                tempDirectory: audioTempDir
            )

            let task = Task {
                try await pipeline.run(
                    video: imported,
                    videoURL: videoURL,
                    options: ASROptions(modelPreset: .tiny, languageHint: "auto"),
                    modelLabel: "WhisperKit tiny"
                ) { _, _ in }
            }

            try await Task.sleep(for: .milliseconds(120))
            task.cancel()

            var caughtCancellation = false
            do {
                _ = try await task.value
            } catch is CancellationError {
                caughtCancellation = true
            }
            #expect(caughtCancellation)

            let leftoverTempFiles = (try? FileManager.default.contentsOfDirectory(atPath: audioTempDir.path)) ?? []
            #expect(leftoverTempFiles.isEmpty)
            let tracks = try await subRepo.fetchTracks(videoId: imported.id)
            #expect(tracks.isEmpty)
        }
    }
}
