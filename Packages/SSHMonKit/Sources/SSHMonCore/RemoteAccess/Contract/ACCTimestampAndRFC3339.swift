import Foundation

// MARK: - Exact Go-Compatible RFC 3339 / RFC 3339Nano Timestamp

/// Exact integer UTC Unix-second + nanosecond (`0...999_999_999`) timestamp matching Go `time.Time` wire semantics.
/// Enforces closed 4-digit UTC RFC 3339 bounds (`0000-01-01T00:00:00Z` through `9999-12-31T23:59:59.999999999Z`)
/// so every valid `ACCTimestamp` value encodes to a valid RFC 3339Nano string and round-trips losslessly.
public struct ACCTimestamp: Codable, Hashable, Equatable, Comparable, Sendable, CustomStringConvertible {
    /// Lower UTC bound: `0000-01-01T00:00:00Z`.
    public static let minSupportedWholeSeconds: Int64 = -62_167_219_200
    /// Upper UTC bound: `9999-12-31T23:59:59Z` (with `nanoseconds` up to `999_999_999`).
    public static let maxSupportedWholeSeconds: Int64 = 253_402_300_799
    /// Proleptic Gregorian whole Unix seconds for Go's zero `time.Time{}` (`0001-01-01T00:00:00Z`).
    public static let goZeroTimeWholeSeconds: Int64 = -62_135_596_800
    public static let goZero = ACCTimestamp(validatedWholeSeconds: goZeroTimeWholeSeconds, nanoseconds: 0)

    public let wholeSecondsSinceEpoch: Int64
    public let nanoseconds: Int32

    private init(validatedWholeSeconds: Int64, nanoseconds: Int32) {
        self.wholeSecondsSinceEpoch = validatedWholeSeconds
        self.nanoseconds = nanoseconds
    }

    /// Overflow-safe failable initializer enforcing closed UTC `0000...9999` RFC 3339 bounds.
    public init?(wholeSecondsSinceEpoch: Int64, nanoseconds: Int32 = 0) {
        let nanosPerSecond: Int64 = 1_000_000_000
        let ns64 = Int64(nanoseconds)
        var deltaSec = ns64 / nanosPerSecond
        var rem = ns64 % nanosPerSecond
        if rem < 0 {
            rem += nanosPerSecond
            deltaSec -= 1
        }
        let (sec, overflow) = wholeSecondsSinceEpoch.addingReportingOverflow(deltaSec)
        guard !overflow,
              (Self.minSupportedWholeSeconds...Self.maxSupportedWholeSeconds).contains(sec) else {
            return nil
        }
        self.wholeSecondsSinceEpoch = sec
        self.nanoseconds = Int32(rem)
    }

    /// Throwing convenience initializer validating overflow and UTC `0000...9999` RFC 3339 bounds.
    public init(validatingWholeSeconds wholeSecondsSinceEpoch: Int64, nanoseconds: Int32 = 0) throws {
        guard let parsed = ACCTimestamp(wholeSecondsSinceEpoch: wholeSecondsSinceEpoch, nanoseconds: nanoseconds) else {
            throw ACCContractError.invalidValue(
                field: "timestamp",
                reason: "timestamp is outside valid RFC 3339 UTC range (0000-01-01T00:00:00Z...9999-12-31T23:59:59.999999999Z)"
            )
        }
        self = parsed
    }

    /// Failable `Date` conversion rejecting non-finite (`NaN`, `±infinity`) and out-of-range dates without trapping.
    public init?(_ date: Date) {
        let raw = date.timeIntervalSince1970
        guard raw.isFinite,
              raw >= Double(Self.minSupportedWholeSeconds),
              raw < Double(Self.maxSupportedWholeSeconds + 1) else {
            return nil
        }
        let floored = floor(raw)
        var sec = Int64(floored)
        var ns = Int32(((raw - floored) * 1_000_000_000.0).rounded())
        if ns >= 1_000_000_000 {
            sec += 1
            ns -= 1_000_000_000
        } else if ns < 0 {
            ns = 0
        }
        guard (Self.minSupportedWholeSeconds...Self.maxSupportedWholeSeconds).contains(sec) else {
            return nil
        }
        self.wholeSecondsSinceEpoch = sec
        self.nanoseconds = ns
    }

    /// Throwing `Date` conversion rejecting non-finite and out-of-range dates.
    public init(validating date: Date) throws {
        guard let parsed = ACCTimestamp(date) else {
            throw ACCContractError.invalidValue(
                field: "timestamp",
                reason: "date is non-finite or outside valid RFC 3339 UTC range"
            )
        }
        self = parsed
    }

    public var isGoZeroTime: Bool {
        wholeSecondsSinceEpoch == Self.goZeroTimeWholeSeconds && nanoseconds == 0
    }

    public var date: Date {
        Date(timeIntervalSince1970: Double(wholeSecondsSinceEpoch) + Double(nanoseconds) / 1_000_000_000.0)
    }

    /// Canonical UTC Go `time.RFC3339Nano` representation (omits fraction when `nanoseconds == 0`,
    /// trims trailing fractional zeros when `nanoseconds > 0`).
    public var rfc3339String: String {
        ACCRFC3339Parser.formatExact(
            wholeSecondsSinceEpoch: wholeSecondsSinceEpoch,
            nanoseconds: nanoseconds
        )
    }

    public var description: String { rfc3339String }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.wholeSecondsSinceEpoch != rhs.wholeSecondsSinceEpoch {
            return lhs.wholeSecondsSinceEpoch < rhs.wholeSecondsSinceEpoch
        }
        return lhs.nanoseconds < rhs.nanoseconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = ACCRFC3339Parser.parseExact(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid RFC3339 timestamp: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rfc3339String)
    }
}

/// Validates that contract timestamps are not Go's zero `time.Time{}` (`0001-01-01T00:00:00Z`).
public enum ACCTimestampValidation {
    public static let goZeroTimeWholeSeconds: Int64 = ACCTimestamp.goZeroTimeWholeSeconds
    public static let goZeroTimeUnixSeconds: TimeInterval = TimeInterval(goZeroTimeWholeSeconds)
    public static let goZeroTime = Date(timeIntervalSince1970: goZeroTimeUnixSeconds)

    public static func isGoZeroTime(_ timestamp: ACCTimestamp) -> Bool {
        timestamp.isGoZeroTime
    }

    public static func requireNonZero(_ timestamp: ACCTimestamp, field: String) throws {
        guard !timestamp.isGoZeroTime else {
            throw ACCContractError.invalidValue(
                field: field,
                reason: "timestamp is required and must not be Go zero time (0001-01-01T00:00:00Z)"
            )
        }
    }
}

/// Deterministic, non-throwing, proleptic-Gregorian RFC 3339 / RFC 3339Nano parser matching Go `time.Time.UnmarshalJSON`.
/// Requires uppercase `'T'` and `'Z'` (matching Go), truncates fractional digits beyond 9 to nanoseconds,
/// and rejects UTC years outside `0000...9999` (e.g. `9999-12-31T23:59:59-01:00` or `0000-01-01T00:00:00+01:00`).
enum ACCRFC3339Parser {
    static func parseExact(_ raw: String) -> ACCTimestamp? {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 20,
              bytes[4] == 0x2D, bytes[7] == 0x2D,
              bytes[10] == 0x54, // uppercase 'T' only (matches Go time.RFC3339)
              bytes[13] == 0x3A, bytes[16] == 0x3A,
              let year = parseFixedInt(bytes, start: 0, length: 4),
              let month = parseFixedInt(bytes, start: 5, length: 2),
              let day = parseFixedInt(bytes, start: 8, length: 2),
              let hour = parseFixedInt(bytes, start: 11, length: 2),
              let minute = parseFixedInt(bytes, start: 14, length: 2),
              let second = parseFixedInt(bytes, start: 17, length: 2) else {
            return nil
        }
        guard (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return nil
        }

        var idx = 19
        var nanos: Int32 = 0
        if idx < bytes.count, bytes[idx] == 0x2E { // '.'
            idx += 1
            let fracStart = idx
            var scale: Int32 = 100_000_000
            while idx < bytes.count, (0x30...0x39).contains(bytes[idx]) {
                if scale > 0 {
                    nanos += Int32(bytes[idx] - 0x30) * scale
                    scale /= 10
                }
                idx += 1
            }
            // At least one fractional digit is required; digits past 9 are truncated (matches Go time.RFC3339Nano).
            guard idx > fracStart else { return nil }
        }

        guard idx < bytes.count else { return nil }
        let tzOffsetSeconds: Int
        let tzByte = bytes[idx]
        if tzByte == 0x5A { // uppercase 'Z' only (matches Go time.RFC3339)
            guard idx + 1 == bytes.count else { return nil }
            tzOffsetSeconds = 0
        } else if tzByte == 0x2B || tzByte == 0x2D { // '+' or '-'
            guard idx + 6 == bytes.count,
                  bytes[idx + 3] == 0x3A,
                  let tzHour = parseFixedInt(bytes, start: idx + 1, length: 2),
                  let tzMinute = parseFixedInt(bytes, start: idx + 4, length: 2),
                  (0...23).contains(tzHour),
                  (0...59).contains(tzMinute) else {
                return nil
            }
            let magnitude = tzHour * 3_600 + tzMinute * 60
            tzOffsetSeconds = tzByte == 0x2D ? -magnitude : magnitude
        } else {
            return nil
        }

        let days = daysSinceUnixEpoch(year: year, month: month, day: day)
        let wholeSeconds = days * 86_400 + Int64(hour * 3_600 + minute * 60 + second - tzOffsetSeconds)
        return ACCTimestamp(wholeSecondsSinceEpoch: wholeSeconds, nanoseconds: nanos)
    }

    static func parse(_ raw: String) -> Date? {
        parseExact(raw)?.date
    }

    static func formatExact(wholeSecondsSinceEpoch: Int64, nanoseconds: Int32) -> String {
        let base = formatWholeSeconds(wholeSecondsSinceEpoch)
        guard nanoseconds > 0 else {
            return "\(base)Z"
        }
        var frac = padZero(Int(nanoseconds), width: 9)
        while frac.last == "0" {
            frac.removeLast()
        }
        return "\(base).\(frac)Z"
    }

    static func format(_ date: Date, includeFractionalSeconds: Bool) -> String {
        let rawSeconds = date.timeIntervalSince1970
        let wholeSeconds: Int64
        let millis: Int
        if includeFractionalSeconds {
            let floored = floor(rawSeconds)
            var roundedMillis = Int(((rawSeconds - floored) * 1_000.0).rounded())
            var sec = Int64(floored)
            if roundedMillis == 1_000 {
                sec += 1
                roundedMillis = 0
            }
            wholeSeconds = sec
            millis = roundedMillis
        } else {
            wholeSeconds = Int64(floor(rawSeconds))
            millis = 0
        }
        let base = formatWholeSeconds(wholeSeconds)
        if includeFractionalSeconds {
            return "\(base).\(padZero(millis, width: 3))Z"
        }
        return "\(base)Z"
    }

    private static func formatWholeSeconds(_ wholeSeconds: Int64) -> String {
        var days = wholeSeconds / 86_400
        var rem = wholeSeconds % 86_400
        if rem < 0 {
            rem += 86_400
            days -= 1
        }
        let hour = Int(rem / 3_600)
        let minute = Int((rem % 3_600) / 60)
        let second = Int(rem % 60)
        let (year, month, day) = civilFromDays(days)
        return "\(padZero(year, width: 4))-\(padZero(month, width: 2))-\(padZero(day, width: 2))"
            + "T\(padZero(hour, width: 2)):\(padZero(minute, width: 2)):\(padZero(second, width: 2))"
    }

    private static func padZero(_ value: Int, width: Int) -> String {
        let s = String(value)
        if s.count >= width { return s }
        return String(repeating: "0", count: width - s.count) + s
    }

    /// Howard Hinnant's exact inverse converting days since 1970-01-01 to proleptic Gregorian `(year, month, day)`.
    private static func civilFromDays(_ daysSinceEpoch: Int64) -> (year: Int, month: Int, day: Int) {
        let z = daysSinceEpoch + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        let year = y + (month <= 2 ? 1 : 0)
        return (Int(year), Int(month), Int(day))
    }

    private static func parseFixedInt(_ bytes: [UInt8], start: Int, length: Int) -> Int? {
        var value = 0
        for offset in 0..<length {
            let b = bytes[start + offset]
            guard (0x30...0x39).contains(b) else { return nil }
            value = value * 10 + Int(b - 0x30)
        }
        return value
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: isLeapYear(year) ? 29 : 28
        default: 0
        }
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    /// Howard Hinnant's exact proleptic Gregorian days since 1970-01-01.
    private static func daysSinceUnixEpoch(year: Int, month: Int, day: Int) -> Int64 {
        let adjYear = Int64(month <= 2 ? year - 1 : year)
        let era = (adjYear >= 0 ? adjYear : adjYear - 399) / 400
        let yoe = adjYear - era * 400
        let doy = Int64((153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1)
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
