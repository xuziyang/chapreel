import ChapReelCore
import Foundation

/// Default configuration and subtitle appearance settings for video playback.
public struct PlayerConfiguration: Codable, Equatable, Sendable {
    public var defaultPlaybackRate: Double
    public var subtitleFontSize: Double
    public var subtitleBottomOffset: Double
    public var rememberPlaybackPosition: Bool

    public init(
        defaultPlaybackRate: Double = 1.0,
        subtitleFontSize: Double = 28.0,
        subtitleBottomOffset: Double = 24.0,
        rememberPlaybackPosition: Bool = true
    ) {
        self.defaultPlaybackRate = defaultPlaybackRate
        self.subtitleFontSize = subtitleFontSize
        self.subtitleBottomOffset = subtitleBottomOffset
        self.rememberPlaybackPosition = rememberPlaybackPosition
    }
}
