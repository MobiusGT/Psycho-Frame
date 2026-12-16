import CoreMedia
import ReelCore

/// The stream's unmodified FFmpeg numerator and denominator.
public typealias Rational = ReelCore.Rational

/// An absolute stream timestamp and its position relative to the stream origin, in the same ticks.
/// Durations use a zero origin. No intermediate floating-point or microsecond rescaling is involved.
public struct RationalTime: Hashable, Sendable {
    /// Absolute container timestamp in ``timebase`` ticks.
    public let rawPTS: Int64
    /// Timestamp relative to the stream start, in the same ticks.
    public let normalizedPTS: Int64
    /// Stream time base (seconds per tick).
    public let timebase: Rational

    /// Creates a time from a container timestamp and the stream's start timestamp.
    public init(rawPTS: Int64, startPTS: Int64 = 0, timebase: Rational) {
        self.rawPTS = rawPTS
        self.normalizedPTS = Int64(clamping: Int128(rawPTS) - Int128(startPTS))
        self.timebase = timebase
    }

    /// Exact container time for the sample renderer, or invalid if CMTime cannot represent it.
    public var rawCMTime: CMTime { convert(rawPTS) }
    /// Zero-based editor time.
    public var cmTime: CMTime { convert(normalizedPTS) }
    /// ``rawCMTime`` in milliseconds.
    public var rawMilliseconds: Double { rawCMTime.seconds * 1_000 }
    /// ``cmTime`` (normalized) in milliseconds.
    public var milliseconds: Double { cmTime.seconds * 1_000 }

    private func convert(_ ticks: Int64) -> CMTime {
        guard timebase.num > 0, timebase.den > 0 else { return .invalid }
        let value = Int128(ticks) * Int128(timebase.num)
        if let exact = Int64(exactly: value) {
            return CMTime(value: exact, timescale: timebase.den)
        }
        // Only reduce the scale when the unreduced product does not fit CMTimeValue.
        var divisor = Int128(timebase.den)
        var remainder = abs(value)
        while remainder != 0 { (divisor, remainder) = (remainder, divisor % remainder) }
        guard let reduced = Int64(exactly: value / divisor) else { return .invalid }
        return CMTime(value: reduced, timescale: timebase.den / Int32(divisor))
    }

    static func ticks(_ time: CMTime, in base: Rational) -> Int64? {
        guard time.isNumeric, base.num > 0, base.den > 0 else { return nil }
        let numerator = Int128(time.value) * Int128(base.den)
        let denominator = Int128(time.timescale) * Int128(base.num)
        guard denominator > 0, numerator % denominator == 0 else { return nil }
        return Int64(exactly: numerator / denominator)
    }
}
