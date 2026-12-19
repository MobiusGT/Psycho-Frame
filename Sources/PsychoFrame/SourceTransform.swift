import CReelDeps
import Foundation
import ReelCore

/// Field dominance for temporal reconstruction.
public enum FieldParity: String, Sendable, Codable, Hashable {
    /// Follow the source flags.
    case auto
    /// Display the top field first.
    case tff
    /// Display the bottom field first.
    case bff
}

/// Bob and weave deinterlacing settings for FFmpeg's bwdif filter.
public struct BWDIFConfiguration: Sendable, Hashable, Codable {
    /// Output cadence for deinterlaced pictures.
    public enum Mode: String, Sendable, Hashable, Codable {
        /// Emit one picture per input picture.
        case sendFrame = "send_frame"
        /// Emit one picture per input field.
        case sendField = "send_field"
    }

    /// Selects which pictures need reconstruction.
    public enum Deint: String, Sendable, Hashable, Codable {
        /// Reconstruct every picture.
        case all
        /// Pass through pictures marked progressive.
        case interlaced
    }

    /// Output cadence.
    public let mode: Mode
    /// Field dominance.
    public let parity: FieldParity
    /// Selection of input pictures.
    public let deint: Deint

    /// Creates a deinterlacer that defaults to one output per field.
    public init(mode: Mode = .sendField, parity: FieldParity = .auto, deint: Deint = .all) {
        self.mode = mode
        self.parity = parity
        self.deint = deint
    }
}

/// Timing treatment after inverse telecine.
public enum MixedCadencePolicy: Sendable, Hashable, Codable {
    /// Retain the cadence produced by decimation.
    case cfrDecimate
    /// Smooth uneven timestamps with dejudder.
    case dejudder
    /// Duplicate or drop reconstructed pictures to reach this rate.
    case normalizeFPS(RationalFrameRate)
}

/// Field reconstruction and cadence removal for telecined video.
public struct IVTCConfiguration: Sendable, Hashable, Codable {
    /// Reconstruction algorithm.
    public enum Method: String, Sendable, Hashable, Codable {
        /// Match fields, then discard a duplicate in each cycle.
        case fieldmatchDecimate
        /// Use the GPL-only pullup filter, which removes repeats itself.
        case pullup
    }

    /// Reconstruction algorithm.
    public let method: Method
    /// Source field order.
    public let parity: FieldParity
    /// Input pictures per decimation cycle, from 2 through 25.
    public let cycle: Int
    /// Timing treatment following reconstruction.
    public let mixedCadence: MixedCadencePolicy

    /// Creates settings for 3:2 telecine by default.
    public init(method: Method = .fieldmatchDecimate, parity: FieldParity = .auto, cycle: Int = 5,
                mixedCadence: MixedCadencePolicy = .cfrDecimate) {
        self.method = method
        self.parity = parity
        self.cycle = cycle
        self.mixedCadence = mixedCadence
    }
}

/// An off-clock transform or extraction failure.
public enum FrameExtractionError: Error, Sendable, Equatable {
    /// A requested filter or decoder feature is absent from the linked build.
    case unavailable(String)
    /// The requested picture is outside the output timeline.
    case outOfRange
    /// The host's shared resource budget denied admission.
    case budgetExceeded
    /// An unsupported pixel layout or target was requested.
    case unsupportedFormat(String)
}

/// A temporal edit applied before any per-request spatial conversion.
public enum SourceTransform: Sendable, Hashable, Codable {
    /// Preserve source samples and timing.
    case none
    /// Keep every picture and assign consecutive exact frame periods.
    case assumeFPS(RationalFrameRate)
    /// Produce progressive pictures using bwdif.
    case deinterlace(BWDIFConfiguration)
    /// Reconstruct film pictures and remove repeated fields.
    case ivtc(IVTCConfiguration)

    /// Retimes a hardware or software identity without accessing pixels.
    /// Non-retiming edits require the filter pipeline and throw an invalid argument error.
    public func retime(_ source: FrameIdentity, ordinal: Int) throws -> FrameIdentity {
        guard case .assumeFPS(let rate) = self, ordinal >= 0, ordinal < Int.max,
              rate.numerator > 0, rate.denominator > 0 else { throw TimelineError.invalidArgument }
        let period = Rational(rate.denominator, rate.numerator)
        let start = RationalTime(rawPTS: Int64(ordinal), timebase: period)
        let end = RationalTime(rawPTS: Int64(ordinal + 1), timebase: period)
        return source.output(ordinal: ordinal, interval: start...end, contributors: [
            .init(sourceOrdinal: source.presentationIndex ?? ordinal, bdmvSegmentOccurrence: source.bdmvSegmentOccurrence)
        ])
    }

    var temporal: Bool {
        switch self {
        case .none, .assumeFPS: false
        case .ivtc, .deinterlace: true
        }
    }

    func filters(depth: Int) throws -> String? {
        switch self {
        case .none: return nil
        case .assumeFPS(let rate): return "assumeFPS=\(rate.numerator)/\(rate.denominator)"
        case .deinterlace(let config):
            return "bwdif=mode=\(config.mode.rawValue):parity=\(config.parity.rawValue):deint=\(config.deint.rawValue)"
        case .ivtc(let config):
            var graph: String
            switch config.method {
            case .fieldmatchDecimate:
                guard (2...25).contains(config.cycle) else { throw TimelineError.invalidArgument }
                let order = "order=\(config.parity.rawValue)"
                graph = depth > 8
                    ? "split[analysis][clean];[analysis]scale,format=yuv420p[main];[main][clean]fieldmatch=ppsrc=1:\(order)"
                    : "fieldmatch=\(order)"
                graph += ",decimate=cycle=\(config.cycle)"
            case .pullup:
                guard PsychoFrame.buildFlavor == .gpl, avfilter_get_by_name("pullup") != nil else {
                    throw FrameExtractionError.unavailable("pullup")
                }
                graph = "pullup"
            }
            switch config.mixedCadence {
            case .cfrDecimate: break
            case .dejudder: graph += ",dejudder"
            case .normalizeFPS(let rate):
                guard rate.numerator > 0, rate.denominator > 0 else { throw TimelineError.invalidArgument }
                graph += ",fps=fps=\(rate.numerator)/\(rate.denominator)"
            }
            return graph
        }
    }
}

extension FrameIdentity {
    func output(ordinal: Int?, interval: ClosedRange<RationalTime>?, contributors: [ContributingFrameReference],
                request: UUID? = nil) -> Self {
        Self(sourceID: sourceID, sourceRevision: sourceRevision, streamIndex: streamIndex,
             bdmvSegmentOccurrence: bdmvSegmentOccurrence, originalPTS: originalPTS, originalDTS: originalDTS,
             originalDuration: originalDuration, normalizedTimelinePTS: normalizedTimelinePTS,
             transformedInterval: interval, presentationIndex: presentationIndex, transformedOrdinal: ordinal,
             decoderInstanceID: decoderInstanceID, syncGenerationID: syncGenerationID, requestID: request ?? requestID,
             decodePath: decodePath, transformRevision: transformRevision &+ (ordinal == nil ? 0 : 1),
             contributingSourceFrames: contributors, timestampProvenance: timestampProvenance, timingConfidence: timingConfidence)
    }
}
