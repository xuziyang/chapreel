import Foundation

/// Errors thrown when parsing subtitle timestamps.
public enum TimestampParseError: Error, Equatable, Sendable {
    case invalidFormat(String)
}

/// Formatting and parsing helpers for millisecond-precision media timestamps.
public enum TimestampFormatter {
    /// Formats milliseconds as `HH:MM:SS,mmm` (SRT) or `HH:MM:SS.mmm` (VTT).
    public static func formatSubtitle(_ milliseconds: Int64, decimalSeparator: Character = ",") -> String {
        let clamped = max(0, milliseconds)
        let hours = clamped / 3_600_000
        let minutes = (clamped % 3_600_000) / 60_000
        let seconds = (clamped % 60_000) / 1_000
        let millis = clamped % 1_000
        return String(
            format: "%02lld:%02lld:%02lld%@%03lld",
            hours,
            minutes,
            seconds,
            String(decimalSeparator),
            millis
        )
    }

    /// Formats milliseconds for compact UI display (`MM:SS`, or `HH:MM:SS` when >= 1 hour).
    public static func formatDisplay(_ milliseconds: Int64) -> String {
        let clamped = max(0, milliseconds)
        let totalSeconds = clamped / 1_000
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%02lld:%02lld:%02lld", hours, minutes, seconds)
        }
        return String(format: "%02lld:%02lld", minutes, seconds)
    }

    /// Parses an SRT/VTT timestamp (`HH:MM:SS,mmm`, `HH:MM:SS.mmm`, or `MM:SS.mmm`) into milliseconds.
    public static func parseSubtitle(_ raw: String) throws -> Int64 {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
        let mainParts = normalized.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard !mainParts.isEmpty else {
            throw TimestampParseError.invalidFormat(raw)
        }

        let timeParts = mainParts[0].split(separator: ":", omittingEmptySubsequences: false)
        let hours: Int64
        let minutes: Int64
        let seconds: Int64

        switch timeParts.count {
        case 2:
            guard let m = Int64(timeParts[0]), let s = Int64(timeParts[1]) else {
                throw TimestampParseError.invalidFormat(raw)
            }
            hours = 0
            minutes = m
            seconds = s
        case 3:
            guard let h = Int64(timeParts[0]), let m = Int64(timeParts[1]), let s = Int64(timeParts[2]) else {
                throw TimestampParseError.invalidFormat(raw)
            }
            hours = h
            minutes = m
            seconds = s
        default:
            throw TimestampParseError.invalidFormat(raw)
        }

        guard hours >= 0, (0..<60).contains(minutes), (0..<60).contains(seconds) else {
            throw TimestampParseError.invalidFormat(raw)
        }

        let millis: Int64
        if mainParts.count == 2 {
            let fracString = String(mainParts[1])
            guard !fracString.isEmpty, fracString.allSatisfy(\.isNumber) else {
                throw TimestampParseError.invalidFormat(raw)
            }
            let padded = String((fracString + "000").prefix(3))
            guard let parsedMillis = Int64(padded) else {
                throw TimestampParseError.invalidFormat(raw)
            }
            millis = parsedMillis
        } else {
            millis = 0
        }

        return ((hours * 3600) + (minutes * 60) + seconds) * 1_000 + millis
    }
}
