import ChapReelCore
import Foundation
import GRDB

public protocol ChapReelSnakeCaseRecord: Codable, FetchableRecord, PersistableRecord, Sendable {}

public extension ChapReelSnakeCaseRecord {
    static var databaseColumnEncodingStrategy: DatabaseColumnEncodingStrategy { .convertToSnakeCase }
    static var databaseColumnDecodingStrategy: DatabaseColumnDecodingStrategy { .convertFromSnakeCase }
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy { .uppercaseString }
}

extension VideoItem: TableRecord, FetchableRecord, PersistableRecord, ChapReelSnakeCaseRecord { public static let databaseTableName = "videos" }
extension SubtitleTrack: TableRecord, FetchableRecord, PersistableRecord, ChapReelSnakeCaseRecord { public static let databaseTableName = "subtitle_tracks" }
extension SubtitleCue: TableRecord, FetchableRecord, PersistableRecord, ChapReelSnakeCaseRecord { public static let databaseTableName = "subtitle_cues" }
extension Chapter: TableRecord, FetchableRecord, PersistableRecord, ChapReelSnakeCaseRecord { public static let databaseTableName = "chapters" }
extension LibraryFolder: TableRecord, FetchableRecord, PersistableRecord, ChapReelSnakeCaseRecord { public static let databaseTableName = "library_folders" }
extension ReferenceMaterial: TableRecord, FetchableRecord, PersistableRecord, ChapReelSnakeCaseRecord { public static let databaseTableName = "video_references" }

struct VideoSummaryRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "video_summaries"
    private static let encoder = JSONEncoder(), decoder = JSONDecoder()

    var id, videoId: String; var trackId: String?
    var language, providerId, modelName, overviewMd, keyPointsJson, promptVersion: String
    var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id, language
        case videoId = "video_id", trackId = "track_id", providerId = "provider_id"
        case modelName = "model_name", overviewMd = "overview_md", keyPointsJson = "key_points_json"
        case promptVersion = "prompt_version", createdAt = "created_at"
    }

    init(from domain: VideoSummary) throws {
        id = domain.id.uuidString; videoId = domain.videoId.uuidString; trackId = domain.trackId?.uuidString
        language = domain.language; providerId = domain.providerId; modelName = domain.modelName
        overviewMd = domain.overviewMarkdown; promptVersion = domain.promptVersion; createdAt = domain.createdAt
        keyPointsJson = String(decoding: try Self.encoder.encode(domain.keyPoints), as: UTF8.self)
    }

    func toDomain() throws -> VideoSummary {
        VideoSummary(
            id: try PersistenceHelpers.parseUUID(id),
            videoId: try PersistenceHelpers.parseUUID(videoId),
            trackId: try trackId.map { try PersistenceHelpers.parseUUID($0) },
            language: language, providerId: providerId, modelName: modelName,
            overviewMarkdown: overviewMd,
            keyPoints: try Self.decoder.decode([SummaryKeyPoint].self, from: Data(keyPointsJson.utf8)),
            promptVersion: promptVersion, createdAt: createdAt
        )
    }
}

struct AIJobRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "ai_jobs"
    var id, videoId, jobType, status: String; var stageLabel: String?; var progress: Double
    var errorMessage: String?; var retryCount: Int; var payloadJson: String?; var createdAt, updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, status, progress
        case videoId = "video_id", jobType = "job_type", stageLabel = "stage_label"
        case errorMessage = "error_message", retryCount = "retry_count", payloadJson = "payload_json"
        case createdAt = "created_at", updatedAt = "updated_at"
    }

    init(from domain: AIJob) {
        id = domain.id.uuidString; videoId = domain.videoId.uuidString
        jobType = domain.jobType.rawValue; status = domain.status.rawValue
        stageLabel = domain.stageLabel; progress = PersistenceHelpers.clampProgress(domain.progress)
        errorMessage = domain.errorMessage; retryCount = domain.retryCount; payloadJson = domain.payloadJSON
        createdAt = domain.createdAt; updatedAt = domain.updatedAt
    }

    func toDomain() throws -> AIJob {
        guard let parsedType = AIJobType(rawValue: jobType) else { throw PersistenceMappingError.invalidEnumValue(jobType) }
        guard let parsedStatus = AIJobStatus(rawValue: status) else { throw PersistenceMappingError.invalidEnumValue(status) }
        return AIJob(
            id: try PersistenceHelpers.parseUUID(id), videoId: try PersistenceHelpers.parseUUID(videoId),
            jobType: parsedType, status: parsedStatus, stageLabel: stageLabel, progress: progress,
            errorMessage: errorMessage, retryCount: retryCount, payloadJSON: payloadJson,
            createdAt: createdAt, updatedAt: updatedAt
        )
    }
}

enum PersistenceMappingError: Error, Sendable { case invalidUUID(String), invalidEnumValue(String) }

enum PersistenceHelpers {
    @inline(__always) static func parseUUID(_ raw: String) throws -> UUID {
        guard let parsed = UUID(uuidString: raw) else { throw PersistenceMappingError.invalidUUID(raw) }
        return parsed
    }

    @inline(__always) static func clampProgress(_ value: Double) -> Double { value.isFinite ? min(1.0, max(0.0, value)) : 0.0 }
    @inline(__always) static func sanitizePlaybackRate(_ rate: Double) -> Double { (rate.isFinite && rate > 0) ? rate : 1.0 }

    /// Ensures positive, unique, and timeline-consistent sequence numbers without allocating on sorted 1...N.
    static func normalizedSeqs<T: TimelineOrdered>(_ items: [T]) -> [Int] {
        let count = items.count
        guard count > 0 else { return [] }
        if (0..<count).allSatisfy({ items[$0].seq == $0 + 1 && ($0 == 0 || items[$0 - 1].startMs <= items[$0].startMs) }) {
            return Array(1...count)
        }
        let ordered = items.enumerated().sorted { $0.element.startMs != $1.element.startMs ? $0.element.startMs < $1.element.startMs : $0.offset < $1.offset }
        var seen = Set<Int>(); seen.reserveCapacity(count)
        if items.allSatisfy({ $0.seq > 0 && seen.insert($0.seq).inserted }) &&
            (1..<ordered.count).allSatisfy({ ordered[$0 - 1].element.seq <= ordered[$0].element.seq }) {
            return items.map(\.seq)
        }
        var result = [Int](repeating: 0, count: count)
        for (rank, entry) in ordered.enumerated() { result[entry.offset] = rank + 1 }
        return result
    }
}
