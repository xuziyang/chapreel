import Foundation

/// Errors thrown when parsing subtitle timestamps.
public enum TimestampParseError: Error, Equatable, Sendable { case invalidFormat(String) }

/// Formatting and parsing helpers for millisecond-precision media timestamps.
public enum TimestampFormatter {
    @inline(__always) private static func appendTwoDigits(_ value: Int64, to buf: inout [UInt8]) {
        if value >= 100 { buf.append(contentsOf: String(value).utf8); return }
        buf.append(UInt8(48 + value / 10)); buf.append(UInt8(48 + value % 10))
    }

    @inline(__always) private static func appendThreeDigits(_ value: Int64, to buf: inout [UInt8]) {
        buf.append(UInt8(48 + (value / 100) % 10)); buf.append(UInt8(48 + (value / 10) % 10)); buf.append(UInt8(48 + value % 10))
    }

    /// Formats milliseconds as `HH:MM:SS,mmm` (SRT) or `HH:MM:SS.mmm` (VTT).
    public static func formatSubtitle(_ milliseconds: Int64, decimalSeparator: Character = ",") -> String {
        let clamped = max(0, milliseconds)
        var buf: [UInt8] = []; buf.reserveCapacity(16)
        appendTwoDigits(clamped / 3_600_000, to: &buf); buf.append(0x3A)
        appendTwoDigits((clamped % 3_600_000) / 60_000, to: &buf); buf.append(0x3A)
        appendTwoDigits((clamped % 60_000) / 1_000, to: &buf)
        buf.append(contentsOf: String(decimalSeparator).utf8)
        appendThreeDigits(clamped % 1_000, to: &buf)
        return String(decoding: buf, as: UTF8.self)
    }

    /// Formats milliseconds for compact UI display (`MM:SS`, or `HH:MM:SS` when >= 1 hour).
    public static func formatDisplay(_ milliseconds: Int64) -> String {
        let total = max(0, milliseconds) / 1_000
        var buf: [UInt8] = []; buf.reserveCapacity(12)
        if total / 3_600 > 0 { appendTwoDigits(total / 3_600, to: &buf); buf.append(0x3A) }
        appendTwoDigits((total % 3_600) / 60, to: &buf); buf.append(0x3A); appendTwoDigits(total % 60, to: &buf)
        return String(decoding: buf, as: UTF8.self)
    }

    private static func parseASCIIDigits(_ bytes: Substring.UTF8View) -> Int64? {
        guard !bytes.isEmpty else { return nil }
        var value: Int64 = 0
        for byte in bytes {
            guard byte >= 48 && byte <= 57 else { return nil }
            let (mul, ov1) = value.multipliedReportingOverflow(by: 10)
            let (sum, ov2) = mul.addingReportingOverflow(Int64(byte - 48))
            if ov1 || ov2 { return nil }
            value = sum
        }
        return value
    }

    public static func parseSubtitle(_ raw: String) throws -> Int64 {
        try parseSubtitle(raw[...])
    }

    /// Zero-allocation parser for SRT/VTT timestamps (`HH:MM:SS,mmm`, `HH:MM:SS.mmm`, or `MM:SS.mmm`).
    public static func parseSubtitle(_ raw: Substring) throws -> Int64 {
        let utf8 = raw.utf8
        var start = utf8.startIndex, end = utf8.endIndex
        while start < end && (utf8[start] == 0x20 || utf8[start] == 0x09 || utf8[start] == 0x0A || utf8[start] == 0x0D) { start = utf8.index(after: start) }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { end = prev } else { break }
        }
        guard start < end else { throw TimestampParseError.invalidFormat(String(raw)) }

        let sep = utf8[start..<end].firstIndex { $0 == 0x2E || $0 == 0x2C }
        let mainEnd = sep ?? end
        var colons: [Substring.UTF8View.Index] = []
        var cIdx = start
        while cIdx < mainEnd {
            if utf8[cIdx] == 0x3A { colons.append(cIdx) }
            cIdx = utf8.index(after: cIdx)
        }
        let hours, minutes, seconds: Int64
        switch colons.count {
        case 1:
            guard let m = parseASCIIDigits(utf8[start..<colons[0]]),
                  let s = parseASCIIDigits(utf8[utf8.index(after: colons[0])..<mainEnd]) else { throw TimestampParseError.invalidFormat(String(raw)) }
            hours = 0; minutes = m; seconds = s
        case 2:
            guard let h = parseASCIIDigits(utf8[start..<colons[0]]),
                  let m = parseASCIIDigits(utf8[utf8.index(after: colons[0])..<colons[1]]),
                  let s = parseASCIIDigits(utf8[utf8.index(after: colons[1])..<mainEnd]) else { throw TimestampParseError.invalidFormat(String(raw)) }
            hours = h; minutes = m; seconds = s
        default: throw TimestampParseError.invalidFormat(String(raw))
        }
        guard (0..<60).contains(minutes), (0..<60).contains(seconds) else { throw TimestampParseError.invalidFormat(String(raw)) }

        var millis: Int64 = 0
        if let sep {
            let frac = utf8[utf8.index(after: sep)..<end]
            guard !frac.isEmpty, frac.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { throw TimestampParseError.invalidFormat(String(raw)) }
            var count = 0
            for b in frac.prefix(3) { millis = millis * 10 + Int64(b - 48); count += 1 }
            while count < 3 { millis *= 10; count += 1 }
        }

        let (hourSec, ov1) = hours.multipliedReportingOverflow(by: 3_600)
        let (totalSec, ov2) = hourSec.addingReportingOverflow(minutes * 60 + seconds)
        let (totalMs, ov3) = totalSec.multipliedReportingOverflow(by: 1_000)
        let (finalMs, ov4) = totalMs.addingReportingOverflow(millis)
        if ov1 || ov2 || ov3 || ov4 { throw TimestampParseError.invalidFormat(String(raw)) }
        return finalMs
    }
}
