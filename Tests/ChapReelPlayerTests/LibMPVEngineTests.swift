@testable import ChapReelCore
@testable import ChapReelPlayer
import Foundation
import Testing

@Suite("LibMPVEngine Headless Playback Tests")
struct LibMPVEngineTests {
    private enum TestContainer: String, CaseIterable {
        case mp4
        case mkv
        case webm

        var videoCodec: String {
            switch self {
            case .mp4, .mkv: return "libx264"
            case .webm: return "libvpx"
            }
        }

        var audioCodec: String {
            switch self {
            case .mp4, .mkv: return "aac"
            case .webm: return "libopus"
            }
        }
    }

    private func findFFmpeg() -> String? {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func generateSampleVideo(
        ffmpegPath: String,
        container: TestContainer,
        in directory: URL
    ) throws -> URL {
        try generateVideo(
            ffmpegPath: ffmpegPath,
            inputVideoSource: "testsrc2=size=160x120:rate=15:duration=2",
            fileName: "sample.\(container.rawValue)",
            videoCodec: container.videoCodec,
            audioCodec: container.audioCodec,
            in: directory
        )
    }

    private func generateRedVideo(ffmpegPath: String, in directory: URL) throws -> URL {
        try generateVideo(
            ffmpegPath: ffmpegPath,
            inputVideoSource: "color=c=red:size=160x120:rate=15:duration=2",
            fileName: "red.mp4",
            videoCodec: "libx264",
            audioCodec: "aac",
            in: directory
        )
    }

    private func generateVideo(
        ffmpegPath: String,
        inputVideoSource: String,
        fileName: String,
        videoCodec: String,
        audioCodec: String,
        in directory: URL
    ) throws -> URL {
        let outputURL = directory.appendingPathComponent(fileName)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = [
            "-y",
            "-f", "lavfi", "-i", inputVideoSource,
            "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
            "-c:v", videoCodec,
            "-pix_fmt", "yuv420p",
            "-c:a", audioCodec,
            "-shortest",
            outputURL.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return outputURL
    }

    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapReelMPVTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try await body(tempDir)
    }

    private func waitUntil(
        timeoutSeconds: Double = 5.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await MainActor.run(body: condition) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return await MainActor.run(body: condition)
    }

    @Test("Load MP4, MKV, and WebM containers in headless mode")
    func loadMultipleContainers() async throws {
        guard let ffmpeg = findFFmpeg() else {
            return
        }

        try await withTempDirectory { tempDir in
            let engine = await MainActor.run { LibMPVEngine(renderMode: .headless) }

            for container in TestContainer.allCases {
                let sampleURL = try generateSampleVideo(
                    ffmpegPath: ffmpeg,
                    container: container,
                    in: tempDir
                )
                try await engine.load(url: sampleURL, startPositionMs: 0)

                let loaded = await waitUntil {
                    engine.currentState.durationMs >= 1_500 &&
                    !engine.audioTracks.isEmpty &&
                    engine.currentState.videoSize == VideoDimensions(width: 160, height: 120)
                }
                #expect(loaded, "Failed to load metadata for \(container.rawValue)")

                let snapshot = await MainActor.run {
                    (engine.currentState, engine.audioTracks)
                }
                #expect(snapshot.0.durationMs >= 1_500)
                #expect(snapshot.1.count >= 1)
                #expect(snapshot.0.videoSize == VideoDimensions(width: 160, height: 120))
            }

            await engine.stop()
        }
    }

    @Test("Playback controls, seek, rate, volume, mute, and external SRT subtitle")
    func playbackControlsAndExternalSubtitle() async throws {
        guard let ffmpeg = findFFmpeg() else {
            return
        }

        try await withTempDirectory { tempDir in
            let videoURL = try generateSampleVideo(ffmpegPath: ffmpeg, container: .mkv, in: tempDir)
            let srtURL = tempDir.appendingPathComponent("test.srt")
            let srtContent = """
            1
            00:00:00,000 --> 00:00:01,500
            Hello ChapReel
            """
            try srtContent.write(to: srtURL, atomically: true, encoding: .utf8)

            let engine = await MainActor.run { LibMPVEngine(renderMode: .headless) }
            try await engine.load(url: videoURL, startPositionMs: 0)

            let ready = await waitUntil {
                engine.currentState.durationMs >= 1_500
            }
            #expect(ready)

            await engine.pause()
            let paused = await waitUntil { !engine.currentState.isPlaying }
            #expect(paused)

            await engine.play()
            let playing = await waitUntil { engine.currentState.isPlaying }
            #expect(playing)

            await engine.seek(toMs: 1_000)
            let seeked = await waitUntil { engine.currentState.positionMs >= 900 }
            #expect(seeked)

            await engine.setRate(1.5)
            await engine.setVolume(0.5)
            await engine.setMuted(true)
            let controlsApplied = await waitUntil {
                abs(engine.currentState.playbackRate - 1.5) < 0.05 &&
                abs(engine.currentState.volume - 0.5) < 0.05 &&
                engine.currentState.isMuted
            }
            #expect(controlsApplied)

            try await engine.addExternalSubtitle(url: srtURL)
            let subtitleLoaded = await waitUntil { !engine.subtitleTracks.isEmpty }
            #expect(subtitleLoaded)
            let hasSelectedSub = await MainActor.run {
                engine.subtitleTracks.contains { $0.isSelected }
            }
            #expect(hasSelectedSub)

            await engine.stop()
            let isPlayingAfterStop = await MainActor.run { engine.currentState.isPlaying }
            #expect(!isPlayingAfterStop)
        }
    }

    @Test("Loading missing file throws fileNotFound")
    func missingFileThrowsError() async {
        let engine = await MainActor.run { LibMPVEngine(renderMode: .headless) }
        let missingURL = URL(fileURLWithPath: "/tmp/chapreel-nonexistent-\(UUID().uuidString).mp4")
        await #expect(throws: PlaybackEngineError.fileNotFound(missingURL.path)) {
            try await engine.load(url: missingURL, startPositionMs: 0)
        }
        await engine.stop()
    }

    @Test("Embedded mode renders video frames when load precedes attach and across layer re-attach")
    func embeddedModeRendersFramesAcrossAttachLifecycle() async throws {
        guard let ffmpeg = findFFmpeg() else {
            return
        }

        try await withTempDirectory { tempDir in
            let redVideoURL = try generateRedVideo(ffmpegPath: ffmpeg, in: tempDir)
            let engine = await MainActor.run { LibMPVEngine(renderMode: .embedded) }

            // 1. Load before render layer attaches (matches AppState.selectVideo)
            try await engine.load(url: redVideoURL, startPositionMs: 0)
            let layer1 = await MainActor.run { () -> MPVOpenGLLayer in
                let layer = MPVOpenGLLayer()
                engine.attach(renderLayer: layer)
                return layer
            }
            #expect(layer1.hasRenderContext)

            let renderedFirst = await waitUntil {
                guard engine.currentState.videoSize == VideoDimensions(width: 160, height: 120),
                      let rgba = layer1.renderOffscreenCenterPixelRGBA(width: 160, height: 120) else {
                    return false
                }
                return rgba[0] > 200 && rgba[1] < 50 && rgba[2] < 50
            }
            #expect(renderedFirst)

            // 2. Detach layer1 while keeping mpv alive (matches returning to library), load again before layer2 attaches
            await MainActor.run { engine.detach(renderLayer: layer1) }
            #expect(!layer1.hasRenderContext)

            try await engine.load(url: redVideoURL, startPositionMs: 0)
            let layer2 = await MainActor.run { () -> MPVOpenGLLayer in
                let layer = MPVOpenGLLayer()
                engine.attach(renderLayer: layer)
                return layer
            }
            #expect(layer2.hasRenderContext)

            let renderedSecond = await waitUntil {
                guard engine.currentState.videoSize == VideoDimensions(width: 160, height: 120),
                      let rgba = layer2.renderOffscreenCenterPixelRGBA(width: 160, height: 120) else {
                    return false
                }
                return rgba[0] > 200 && rgba[1] < 50 && rgba[2] < 50
            }
            #expect(renderedSecond)

            await engine.stop()
            #expect(!layer2.hasRenderContext)
        }
    }
}
