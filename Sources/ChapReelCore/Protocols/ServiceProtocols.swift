import Foundation

/// Video frame dimensions reported by the playback engine.
public struct VideoDimensions: Equatable, Sendable {
    public var width: Int; public var height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
}

/// Snapshot of current playback state emitted by a playback engine.
public struct PlaybackState: Equatable, Sendable {
    public var isPlaying: Bool; public var positionMs: Int64; public var durationMs: Int64
    public var playbackRate: Double; public var volume: Double; public var isMuted: Bool
    public var currentAudioTrackId: Int?; public var currentSubtitleTrackId: Int?; public var videoSize: VideoDimensions?

    public init(
        isPlaying: Bool = false, positionMs: Int64 = 0, durationMs: Int64 = 0, playbackRate: Double = 1.0,
        volume: Double = 1.0, isMuted: Bool = false, currentAudioTrackId: Int? = nil,
        currentSubtitleTrackId: Int? = nil, videoSize: VideoDimensions? = nil
    ) {
        self.isPlaying = isPlaying; self.positionMs = positionMs; self.durationMs = durationMs
        self.playbackRate = playbackRate; self.volume = volume; self.isMuted = isMuted
        self.currentAudioTrackId = currentAudioTrackId; self.currentSubtitleTrackId = currentSubtitleTrackId; self.videoSize = videoSize
    }
}

/// Descriptor for an embedded or external audio/subtitle track reported by the player.
public struct MediaTrackInfo: Identifiable, Equatable, Sendable {
    public let id: Int; public var title: String?; public var language: String?; public var isSelected: Bool
    public init(id: Int, title: String? = nil, language: String? = nil, isSelected: Bool = false) {
        self.id = id; self.title = title; self.language = language; self.isSelected = isSelected
    }
}

/// Abstraction over the underlying video playback engine (e.g. libmpv).
@MainActor public protocol PlaybackEngine: AnyObject {
    var currentState: PlaybackState { get }; var stateStream: AsyncStream<PlaybackState> { get }
    var audioTracks: [MediaTrackInfo] { get }; var subtitleTracks: [MediaTrackInfo] { get }
    func load(url: URL, startPositionMs: Int64) async throws
    func play() async; func pause() async; func togglePlayPause() async
    func seek(toMs positionMs: Int64) async; func setRate(_ rate: Double) async
    func setVolume(_ volume: Double) async; func setMuted(_ muted: Bool) async
    func selectAudioTrack(id: Int) async; func selectSubtitleTrack(id: Int?) async
    func addExternalSubtitle(url: URL) async throws; func applySubtitleStyle(fontSize: Double, bottomOffset: Double) async
    func stop() async
}

/// Errors thrown while extracting 16kHz PCM audio from local video containers.
public enum AudioExtractionError: Error, Equatable, Sendable {
    case ffmpegNotFound, inputNotFound(String), noAudioStream, processFailed(Int32, String), cancelled
}

/// Extracts mono 16kHz 16-bit PCM WAV audio from any supported video container.
public protocol AudioExtracting: Sendable {
    func extractAudioToWAV(videoURL: URL, durationMs: Int64, outputURL: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws
}

/// Draft cue produced by an ASR engine prior to persistence assignment.
public struct SubtitleCueDraft: Equatable, Sendable {
    public var startMs: Int64; public var endMs: Int64; public var text: String
    public init(startMs: Int64, endMs: Int64, text: String) { self.startMs = startMs; self.endMs = endMs; self.text = text }
}

/// Abstraction over local or remote Automatic Speech Recognition backends.
public protocol ASREngine: Sendable {
    var engineId: String { get }
    func transcribe(audioURL: URL, language: String?, onProgress: @escaping @Sendable (Double, String) -> Void) async throws -> [SubtitleCueDraft]
}

/// Request payload sent to an LLM provider.
public struct LLMRequest: Sendable {
    public var systemPrompt: String?; public var userPrompt: String; public var model: String
    public var temperature: Double; public var maxTokens: Int?; public var responseJSONObject: Bool
    public init(systemPrompt: String? = nil, userPrompt: String, model: String, temperature: Double = 0.2, maxTokens: Int? = nil, responseJSONObject: Bool = false) {
        self.systemPrompt = systemPrompt; self.userPrompt = userPrompt; self.model = model
        self.temperature = temperature; self.maxTokens = maxTokens; self.responseJSONObject = responseJSONObject
    }
}

/// Pluggable LLM supplier protocol supporting cloud and local providers.
public protocol LLMProvider: Sendable {
    var id: String { get }; var displayName: String { get }
    func complete(_ request: LLMRequest) async throws -> String
    func streamComplete(_ request: LLMRequest) -> AsyncThrowingStream<String, Error>
}

/// Persistence contract for video metadata and playback progress.
public protocol VideoRepository: Sendable {
    func upsert(_ video: VideoItem) async throws; func fetch(id: UUID) async throws -> VideoItem?
    func fetch(contentHash: String) async throws -> VideoItem?; func listRecent(limit: Int) async throws -> [VideoItem]
    func listAll() async throws -> [VideoItem]
    func updatePlaybackProgress(videoId: UUID, positionMs: Int64, rate: Double, playedAt: Date) async throws
    func setFavorite(videoId: UUID, isFavorite: Bool) async throws; func setRemoved(videoId: UUID, isRemoved: Bool) async throws; func updateThumbnail(videoId: UUID, thumbnailPath: String?) async throws
    func delete(id: UUID) async throws
}

/// Persistence contract for media library root folders.
public protocol LibraryFolderRepository: Sendable {
    func list() async throws -> [LibraryFolder]; func add(_ folder: LibraryFolder) async throws
    func remove(id: UUID) async throws; func markScanned(id: UUID, at date: Date) async throws
}

/// Persistence contract for subtitle tracks and timed cues.
public protocol SubtitleRepository: Sendable {
    func saveTrack(_ track: SubtitleTrack, cues: [SubtitleCue]) async throws
    func replaceAllTracks(for videoId: UUID, with track: SubtitleTrack, cues: [SubtitleCue]) async throws
    func fetchTracks(videoId: UUID) async throws -> [SubtitleTrack]
    func fetchActiveTrack(videoId: UUID) async throws -> SubtitleTrack?
    func setActiveTrack(videoId: UUID, trackId: UUID) async throws
    func fetchCues(trackId: UUID) async throws -> [SubtitleCue]
    func updateCueText(cueId: Int64, text: String) async throws
    func updateCuesText(_ updates: [(cueId: Int64, text: String)]) async throws
    func deleteTrack(id: UUID) async throws
}

/// Persistence contract for reference materials attached to videos.
public protocol ReferenceMaterialRepository: Sendable {
    func upsert(_ material: ReferenceMaterial) async throws
    func fetch(videoId: UUID) async throws -> [ReferenceMaterial]
    func delete(id: UUID) async throws
}

/// Persistence contract for AI summaries and chapters.
public protocol AnalysisRepository: Sendable {
    func saveSummary(_ summary: VideoSummary) async throws; func fetchLatestSummary(videoId: UUID) async throws -> VideoSummary?
    func replaceChapters(videoId: UUID, source: ChapterSource, chapters: [Chapter]) async throws; func fetchChapters(videoId: UUID) async throws -> [Chapter]
    func upsertChapter(_ chapter: Chapter) async throws; func deleteChapter(id: UUID) async throws
}

/// Persistence contract for asynchronous AI jobs.
public protocol JobRepository: Sendable {
    func create(_ job: AIJob) async throws
    func updateProgress(jobId: UUID, status: AIJobStatus, stageLabel: String?, progress: Double, errorMessage: String?) async throws
    func incrementRetry(jobId: UUID) async throws; func fetch(id: UUID) async throws -> AIJob?
    func list(videoId: UUID) async throws -> [AIJob]; func listActive() async throws -> [AIJob]
    func markInterruptedJobsAsFailed() async throws
}
