import ChapReelCore
import Foundation
import GRDB

struct VideoRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "videos"

    var id: String
    var contentHash: String
    var filePath: String
    var bookmarkData: Data?
    var title: String
    var durationMs: Int64
    var width: Int?
    var height: Int?
    var fileSize: Int64
    var thumbnailPath: String?
    var lastPositionMs: Int64
    var playbackRate: Double
    var isFavorite: Bool
    var lastPlayedAt: Date?
    var createdAt: Date
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case contentHash = "content_hash"
        case filePath = "file_path"
        case bookmarkData = "bookmark_data"
        case title
        case durationMs = "duration_ms"
        case width
        case height
        case fileSize = "file_size"
        case thumbnailPath = "thumbnail_path"
        case lastPositionMs = "last_position_ms"
        case playbackRate = "playback_rate"
        case isFavorite = "is_favorite"
        case lastPlayedAt = "last_played_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(from domain: VideoItem) {
        self.id = domain.id.uuidString
        self.contentHash = domain.contentHash
        self.filePath = domain.filePath
        self.bookmarkData = domain.bookmarkData
        self.title = domain.title
        self.durationMs = domain.durationMs
        self.width = domain.width
        self.height = domain.height
        self.fileSize = domain.fileSize
        self.thumbnailPath = domain.thumbnailPath
        self.lastPositionMs = domain.lastPositionMs
        self.playbackRate = domain.playbackRate
        self.isFavorite = domain.isFavorite
        self.lastPlayedAt = domain.lastPlayedAt
        self.createdAt = domain.createdAt
        self.updatedAt = domain.updatedAt
    }

    func toDomain() throws -> VideoItem {
        guard let uuid = UUID(uuidString: id) else {
            throw PersistenceMappingError.invalidUUID(id)
        }
        return VideoItem(
            id: uuid,
            contentHash: contentHash,
            filePath: filePath,
            bookmarkData: bookmarkData,
            title: title,
            durationMs: durationMs,
            width: width,
            height: height,
            fileSize: fileSize,
            thumbnailPath: thumbnailPath,
            lastPositionMs: lastPositionMs,
            playbackRate: playbackRate,
            isFavorite: isFavorite,
            lastPlayedAt: lastPlayedAt,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

struct SubtitleTrackRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "subtitle_tracks"

    var id: String
    var videoId: String
    var sourceType: String
    var language: String
    var label: String
    var modelName: String?
    var isActive: Bool
    var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case videoId = "video_id"
        case sourceType = "source_type"
        case language
        case label
        case modelName = "model_name"
        case isActive = "is_active"
        case createdAt = "created_at"
    }

    init(from domain: SubtitleTrack) {
        self.id = domain.id.uuidString
        self.videoId = domain.videoId.uuidString
        self.sourceType = domain.sourceType.rawValue
        self.language = domain.language
        self.label = domain.label
        self.modelName = domain.modelName
        self.isActive = domain.isActive
        self.createdAt = domain.createdAt
    }

    func toDomain() throws -> SubtitleTrack {
        guard let uuid = UUID(uuidString: id), let videoUUID = UUID(uuidString: videoId) else {
            throw PersistenceMappingError.invalidUUID(id)
        }
        guard let source = SubtitleSourceType(rawValue: sourceType) else {
            throw PersistenceMappingError.invalidEnumValue(sourceType)
        }
        return SubtitleTrack(
            id: uuid,
            videoId: videoUUID,
            sourceType: source,
            language: language,
            label: label,
            modelName: modelName,
            isActive: isActive,
            createdAt: createdAt
        )
    }
}

struct SubtitleCueRecord: Codable, FetchableRecord, MutablePersistableRecord, Sendable {
    static let databaseTableName = "subtitle_cues"

    var id: Int64?
    var trackId: String
    var seq: Int
    var startMs: Int64
    var endMs: Int64
    var text: String
    var translatedText: String?
    var isEdited: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case trackId = "track_id"
        case seq
        case startMs = "start_ms"
        case endMs = "end_ms"
        case text
        case translatedText = "translated_text"
        case isEdited = "is_edited"
    }

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    init(from domain: SubtitleCue) {
        self.id = domain.id
        self.trackId = domain.trackId.uuidString
        self.seq = domain.seq
        self.startMs = domain.startMs
        self.endMs = domain.endMs
        self.text = domain.text
        self.translatedText = domain.translatedText
        self.isEdited = domain.isEdited
    }

    func toDomain() throws -> SubtitleCue {
        guard let trackUUID = UUID(uuidString: trackId) else {
            throw PersistenceMappingError.invalidUUID(trackId)
        }
        return SubtitleCue(
            id: id,
            trackId: trackUUID,
            seq: seq,
            startMs: startMs,
            endMs: endMs,
            text: text,
            translatedText: translatedText,
            isEdited: isEdited
        )
    }
}

struct VideoSummaryRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "video_summaries"

    var id: String
    var videoId: String
    var trackId: String?
    var language: String
    var providerId: String
    var modelName: String
    var overviewMd: String
    var keyPointsJson: String
    var promptVersion: String
    var createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case videoId = "video_id"
        case trackId = "track_id"
        case language
        case providerId = "provider_id"
        case modelName = "model_name"
        case overviewMd = "overview_md"
        case keyPointsJson = "key_points_json"
        case promptVersion = "prompt_version"
        case createdAt = "created_at"
    }

    init(from domain: VideoSummary) throws {
        self.id = domain.id.uuidString
        self.videoId = domain.videoId.uuidString
        self.trackId = domain.trackId?.uuidString
        self.language = domain.language
        self.providerId = domain.providerId
        self.modelName = domain.modelName
        self.overviewMd = domain.overviewMarkdown
        let jsonData = try JSONEncoder().encode(domain.keyPoints)
        self.keyPointsJson = String(decoding: jsonData, as: UTF8.self)
        self.promptVersion = domain.promptVersion
        self.createdAt = domain.createdAt
    }

    func toDomain() throws -> VideoSummary {
        guard let uuid = UUID(uuidString: id), let videoUUID = UUID(uuidString: videoId) else {
            throw PersistenceMappingError.invalidUUID(id)
        }
        let trackUUID: UUID?
        if let trackId {
            guard let parsed = UUID(uuidString: trackId) else {
                throw PersistenceMappingError.invalidUUID(trackId)
            }
            trackUUID = parsed
        } else {
            trackUUID = nil
        }

        let keyPoints = try JSONDecoder().decode(
            [SummaryKeyPoint].self,
            from: Data(keyPointsJson.utf8)
        )
        return VideoSummary(
            id: uuid,
            videoId: videoUUID,
            trackId: trackUUID,
            language: language,
            providerId: providerId,
            modelName: modelName,
            overviewMarkdown: overviewMd,
            keyPoints: keyPoints,
            promptVersion: promptVersion,
            createdAt: createdAt
        )
    }
}

struct ChapterRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "chapters"

    var id: String
    var videoId: String
    var source: String
    var seq: Int
    var title: String
    var summary: String?
    var startMs: Int64
    var endMs: Int64
    var isEdited: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case videoId = "video_id"
        case source
        case seq
        case title
        case summary
        case startMs = "start_ms"
        case endMs = "end_ms"
        case isEdited = "is_edited"
    }

    init(from domain: Chapter) {
        self.id = domain.id.uuidString
        self.videoId = domain.videoId.uuidString
        self.source = domain.source.rawValue
        self.seq = domain.seq
        self.title = domain.title
        self.summary = domain.summary
        self.startMs = domain.startMs
        self.endMs = domain.endMs
        self.isEdited = domain.isEdited
    }

    func toDomain() throws -> Chapter {
        guard let uuid = UUID(uuidString: id), let videoUUID = UUID(uuidString: videoId) else {
            throw PersistenceMappingError.invalidUUID(id)
        }
        guard let parsedSource = ChapterSource(rawValue: source) else {
            throw PersistenceMappingError.invalidEnumValue(source)
        }
        return Chapter(
            id: uuid,
            videoId: videoUUID,
            source: parsedSource,
            seq: seq,
            title: title,
            summary: summary,
            startMs: startMs,
            endMs: endMs,
            isEdited: isEdited
        )
    }
}

struct AIJobRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "ai_jobs"

    var id: String
    var videoId: String
    var jobType: String
    var status: String
    var stageLabel: String?
    var progress: Double
    var errorMessage: String?
    var retryCount: Int
    var payloadJson: String?
    var createdAt: Date
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case videoId = "video_id"
        case jobType = "job_type"
        case status
        case stageLabel = "stage_label"
        case progress
        case errorMessage = "error_message"
        case retryCount = "retry_count"
        case payloadJson = "payload_json"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(from domain: AIJob) {
        self.id = domain.id.uuidString
        self.videoId = domain.videoId.uuidString
        self.jobType = domain.jobType.rawValue
        self.status = domain.status.rawValue
        self.stageLabel = domain.stageLabel
        self.progress = domain.progress
        self.errorMessage = domain.errorMessage
        self.retryCount = domain.retryCount
        self.payloadJson = domain.payloadJSON
        self.createdAt = domain.createdAt
        self.updatedAt = domain.updatedAt
    }

    func toDomain() throws -> AIJob {
        guard let uuid = UUID(uuidString: id), let videoUUID = UUID(uuidString: videoId) else {
            throw PersistenceMappingError.invalidUUID(id)
        }
        guard let parsedType = AIJobType(rawValue: jobType) else {
            throw PersistenceMappingError.invalidEnumValue(jobType)
        }
        guard let parsedStatus = AIJobStatus(rawValue: status) else {
            throw PersistenceMappingError.invalidEnumValue(status)
        }
        return AIJob(
            id: uuid,
            videoId: videoUUID,
            jobType: parsedType,
            status: parsedStatus,
            stageLabel: stageLabel,
            progress: progress,
            errorMessage: errorMessage,
            retryCount: retryCount,
            payloadJSON: payloadJson,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

enum PersistenceMappingError: Error, Sendable {
    case invalidUUID(String)
    case invalidEnumValue(String)
}
