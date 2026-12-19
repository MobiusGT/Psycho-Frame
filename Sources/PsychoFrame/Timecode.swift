/// Exact frame rate in frames per second. Timecode accepts positive rates rounding to 1...100 fps.
public struct RationalFrameRate: Sendable, Hashable, Codable {
    /// Frame count over the denominator's interval.
    public let numerator: Int32
    /// Interval length in seconds.
    public let denominator: Int32

    /// Stores the supplied fraction without floating-point approximation.
    public init(_ numerator: Int32, _ denominator: Int32 = 1) {
        self.numerator = numerator
        self.denominator = denominator
    }

    /// 24000/1001 frames per second.
    public static let fps23_976 = Self(24_000, 1_001)
    /// 24 frames per second.
    public static let fps24 = Self(24)
    /// 25 frames per second.
    public static let fps25 = Self(25)
    /// 30000/1001 frames per second.
    public static let fps29_97 = Self(30_000, 1_001)
    /// 30 frames per second.
    public static let fps30 = Self(30)
    /// 50 frames per second.
    public static let fps50 = Self(50)
    /// 60000/1001 frames per second.
    public static let fps59_94 = Self(60_000, 1_001)
    /// 60 frames per second.
    public static let fps60 = Self(60)

    fileprivate var nominal: Int64 {
        (Int64(numerator) + Int64(denominator) / 2) / Int64(denominator)
    }

    fileprivate var dropCount: Int64 {
        switch Int64(numerator) * 1_001 {
        case 30_000 * Int64(denominator): 2
        case 60_000 * Int64(denominator): 4
        default: 0
        }
    }
}

/// A zero-based source frame and its SMPTE label. Hours extend beyond 23 without wrapping.
/// The start offset changes only the label, leaving elapsed time relative to source frame zero.
public struct Timecode: Sendable, Hashable, Codable, CustomStringConvertible {
    /// Zero-based frame number relative to the start of the source.
    public let frameNumber: Int64
    /// Exact frames per second.
    public let rate: RationalFrameRate
    /// Whether labels are skipped at minute boundaries.
    public let dropFrame: Bool
    /// Container start label expressed as an absolute frame count.
    public let startFrame: Int64

    /// Rejects negative positions, overflowing absolute counts and unsupported drop-frame rates.
    public init?(frameNumber: Int64, rate: RationalFrameRate, dropFrame: Bool = false, startFrame: Int64 = 0) {
        guard frameNumber >= 0, startFrame >= 0, frameNumber <= Int64.max - startFrame,
              rate.numerator > 0, rate.denominator > 0, (1...100).contains(rate.nominal),
              !dropFrame || rate.dropCount > 0 else { return nil }
        self.frameNumber = frameNumber
        self.rate = rate
        self.dropFrame = dropFrame
        self.startFrame = startFrame
    }

    /// Applies a MOV or MXF start label, inheriting its drop-frame convention.
    public init?(frameNumber: Int64, rate: RationalFrameRate, startTimecode: String) {
        guard let start = Self(startTimecode, rate: rate) else { return nil }
        self.init(frameNumber: frameNumber, rate: rate, dropFrame: start.dropFrame, startFrame: start.frameNumber)
    }

    /// Parses ASCII HH:MM:SS:FF or HH:MM:SS;FF, rejecting skipped labels and positions before the start.
    public init?(_ text: String, rate: RationalFrameRate, startFrame: Int64 = 0) {
        let bytes = Array(text.utf8)
        let end = bytes.count
        guard (11...28).contains(end), bytes[end - 9] == 58, bytes[end - 6] == 58,
              bytes[end - 3] == 58 || bytes[end - 3] == 59,
              end == 11 || bytes[0] != 48, startFrame >= 0 else { return nil }
        func number(_ range: Range<Int>) -> Int128? {
            var value: Int128 = 0
            for digit in bytes[range] {
                guard (48...57).contains(digit) else { return nil }
                value = value * 10 + Int128(digit - 48)
            }
            return value
        }
        let drop = bytes[end - 3] == 59
        guard let hours = number(0..<(end - 9)), let minutes = number((end - 8)..<(end - 6)),
              let seconds = number((end - 5)..<(end - 3)), let frames = number((end - 2)..<end),
              minutes < 60, seconds < 60, rate.denominator > 0, rate.numerator > 0,
              frames < rate.nominal else { return nil }
        let count = drop ? Int128(rate.dropCount) : 0
        if minutes % 10 != 0 && seconds == 0 && frames < count { return nil }
        let totalMinutes = hours * 60 + minutes
        let skipped = count * (totalMinutes - totalMinutes / 10)
        let absolute = (totalMinutes * 60 + seconds) * Int128(rate.nominal) + frames - skipped
        guard let index = Int64(exactly: absolute - Int128(startFrame)) else { return nil }
        self.init(frameNumber: index, rate: rate, dropFrame: drop, startFrame: startFrame)
    }

    /// Converts a normalized time only when it lies exactly on a frame boundary.
    public init?(time: RationalTime, rate: RationalFrameRate, dropFrame: Bool = false, startFrame: Int64 = 0) {
        guard rate.denominator > 0, rate.numerator > 0, time.timebase.num > 0, time.timebase.den > 0 else { return nil }
        let ticks = Int128(time.normalizedPTS) * Int128(time.timebase.num) * Int128(rate.numerator)
        let scale = Int128(time.timebase.den) * Int128(rate.denominator)
        guard ticks % scale == 0, let index = Int64(exactly: ticks / scale) else { return nil }
        self.init(frameNumber: index, rate: rate, dropFrame: dropFrame, startFrame: startFrame)
    }

    /// Elapsed time in exact frame ticks.
    public var rationalTime: RationalTime {
        RationalTime(rawPTS: frameNumber, timebase: Rational(rate.denominator, rate.numerator))
    }

    /// Formats a label by counting complete ten-minute blocks, then shortened minutes.
    public var description: String {
        let fps = Int128(rate.nominal)
        var label = Int128(frameNumber + startFrame)
        if dropFrame {
            let drop = Int128(rate.dropCount)
            let block = fps * 600 - drop * 9
            let shortMinutes = max(0, label % block - drop) / (fps * 60 - drop)
            label += drop * (9 * (label / block) + shortMinutes)
        }
        func pad(_ value: Int128) -> String { (value < 10 ? "0" : "") + String(value) }
        let seconds = label / fps
        let clock = [seconds / 3600, seconds / 60 % 60, seconds % 60].map(pad).joined(separator: ":")
        return clock + (dropFrame ? ";" : ":") + pad(label % fps)
    }

    private enum CodingKeys: CodingKey { case frameNumber, rate, dropFrame, startFrame }

    /// Applies the same validity checks when reading an archived timecode.
    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = try Self(frameNumber: data.decode(Int64.self, forKey: .frameNumber),
                                   rate: data.decode(RationalFrameRate.self, forKey: .rate),
                                   dropFrame: data.decode(Bool.self, forKey: .dropFrame),
                                   startFrame: data.decode(Int64.self, forKey: .startFrame)) else {
            throw DecodingError.dataCorruptedError(forKey: .frameNumber, in: data, debugDescription: "Invalid timecode")
        }
        self = value
    }
}
