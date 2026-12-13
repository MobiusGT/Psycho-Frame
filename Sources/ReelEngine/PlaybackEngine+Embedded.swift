import CoreVideo
import CReelDeps
import ReelCore

/// Package-only sink. The presenter calls this in sample order, before the next frame.
/// No pixel buffers or pointers need to escape the callback.
package protocol VideoObservation: Sendable {
    var includesFrameDetails: Bool { get }
    func started(_ decoder: any VideoDecoding, parameters: CodecParameters, format: VideoFormat)
    func presented(_ frame: DecodedFrame)
    func dropped()
}

extension PlaybackEngine {
    package func setVideoObservation(_ observer: (any VideoObservation)?) {
        videoObservation = observer
    }

    var softwareOptions: SoftwareVideoDecoder.Options {
        .init(raw: configuration.rawVideo, inspect: videoObservation?.includesFrameDetails == true)
    }
}

/// Copied before av_frame_unref, and only for clients requesting per-picture metadata.
package final class FrameDetails: Sendable {
    package let pts: Int64?
    package let duration: Int64
    package let flags: Int32
    package let repeatPict: Int32
    package let pictureType: AVPictureType
    package let color: VideoColor
    package let chromaLocation: AVChromaLocation
    package let bitDepth: Int

    init(_ frame: UnsafePointer<AVFrame>, fallback: VideoColor) {
        let value = frame.pointee
        pts = value.pts == reel_av_nopts() ? nil : value.pts
        duration = value.duration
        flags = value.flags
        repeatPict = value.repeat_pict
        pictureType = value.pict_type
        color = VideoColor(frame: frame).filling(from: fallback)
        chromaLocation = value.chroma_location
        bitDepth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: value.format)).map { Int($0.pointee.comp.0.depth) } ?? 0
    }
}
