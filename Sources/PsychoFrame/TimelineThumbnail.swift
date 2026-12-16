import CoreGraphics
import CoreMedia
import ReelCore
import ReelEngine

/// One keyframe thumbnail from a timeline strip.
public struct TimelineThumbnail: Sendable {
    /// Slot index in the strip, from 0.
    public let index: Int
    /// Actual keyframe PTS. Neighboring slots can reference the same keyframe.
    public let time: RationalTime
    /// Thumbnail image, scaled to fit the requested maximum dimension.
    public let image: CGImage
}

extension PsychoFrameController {
    /// Streams `count` evenly spaced keyframe thumbnails of the open media in the background
    /// (requires ``PsychoFrameCapability/backgroundKeyframeThumbnailStrip``). Cancel the iteration to stop.
    public func generateThumbnailStrip(count: Int, maxDimension: Int) throws -> AsyncThrowingStream<TimelineThumbnail, Error> {
        try requireCapability(.backgroundKeyframeThumbnailStrip)
        guard let mediaInfo else { throw EngineError.notOpen }
        let source = activeSource ?? .file(mediaInfo.url)
        return PsychoFrameTools.generateThumbnailStrip(
            from: source, count: count, maxDimension: maxDimension, dvdCSSLibraryPath: configuration.dvdCSSLibraryPath
        )
    }
}

extension PsychoFrameTools {
    /// Streams `count` evenly spaced keyframe thumbnails of `source` without a controller.
    public static func generateThumbnailStrip(
        from source: MediaSource, count: Int, maxDimension: Int
    ) -> AsyncThrowingStream<TimelineThumbnail, Error> {
        generateThumbnailStrip(from: source, count: count, maxDimension: maxDimension, dvdCSSLibraryPath: nil)
    }

    static func generateThumbnailStrip(
        from source: MediaSource, count: Int, maxDimension: Int, dvdCSSLibraryPath: URL?
    ) -> AsyncThrowingStream<TimelineThumbnail, Error> {
        let cursor = ThumbnailCursor(source: source, count: count, limit: maxDimension, dvdCSSLibraryPath: dvdCSSLibraryPath)
        return AsyncThrowingStream(unfolding: {
            try Task.checkCancellation()
            let job = Task(priority: .background) { try await cursor.next() }
            return try await withTaskCancellationHandler {
                try await job.value
            } onCancel: {
                job.cancel()
                cursor.interrupt.abort()
            }
        })
    }
}

private actor ThumbnailCursor {
    let source: MediaSource
    let count: Int
    let limit: Int
    let dvdCSSLibraryPath: URL?
    nonisolated let interrupt = ReadInterrupt()
    private var decoder: OfflineVideoReader?
    private var index = 0

    init(source: MediaSource, count: Int, limit: Int, dvdCSSLibraryPath: URL?) {
        self.source = source
        self.count = count
        self.limit = limit
        self.dvdCSSLibraryPath = dvdCSSLibraryPath
    }

    func next() throws -> TimelineThumbnail? {
        guard count >= 0, limit > 0 else { throw TimelineError.invalidArgument }
        guard index < count else { decoder = nil; return nil }
        do {
            try Task.checkCancellation()
            if decoder == nil {
                let reader = try source.openEngineReader(
                    interrupt: interrupt, trackLog: false, dvdCSSLibraryPath: dvdCSSLibraryPath
                )
                decoder = try OfflineVideoReader(reader, keyframesOnly: true)
            }
            guard let decoder else { return nil }
            let span = decoder.duration.isFinite ? max(0, decoder.duration) : 0
            let target = span * Double(index) / Double(count)
            let frame = try decoder.image(at: CMTime(seconds: target, preferredTimescale: 1_000_000), maxDimension: limit)
            try Task.checkCancellation()
            defer { index += 1 }
            return TimelineThumbnail(index: index, time: frame.time, image: frame.image)
        } catch {
            decoder = nil
            try Task.checkCancellation()
            throw error
        }
    }
}
