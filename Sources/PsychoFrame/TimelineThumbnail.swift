import CoreGraphics
import CoreMedia
import ReelCore
import ReelEngine

public struct TimelineThumbnail: Sendable {
    public let index: Int
    /// Actual keyframe PTS. Neighboring slots can reference the same keyframe.
    public let time: RationalTime
    public let image: CGImage
}

extension PsychoFrameController {
    public func generateThumbnailStrip(count: Int, maxDimension: Int) throws -> AsyncThrowingStream<TimelineThumbnail, Error> {
        try requireCapability(.backgroundKeyframeThumbnailStrip)
        guard let mediaInfo else { throw EngineError.notOpen }
        let source = activeSource ?? .file(mediaInfo.url)
        return PsychoFrameTools.generateThumbnailStrip(from: source, count: count, maxDimension: maxDimension)
    }
}

extension PsychoFrameTools {
    public static func generateThumbnailStrip(
        from source: MediaSource, count: Int, maxDimension: Int
    ) -> AsyncThrowingStream<TimelineThumbnail, Error> {
        let cursor = ThumbnailCursor(source: source, count: count, limit: maxDimension)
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
    nonisolated let interrupt = ReadInterrupt()
    private var decoder: OfflineVideoReader?
    private var index = 0

    init(source: MediaSource, count: Int, limit: Int) {
        self.source = source
        self.count = count
        self.limit = limit
    }

    func next() throws -> TimelineThumbnail? {
        guard count >= 0, limit > 0 else { throw TimelineError.invalidArgument }
        guard index < count else { decoder = nil; return nil }
        do {
            try Task.checkCancellation()
            if decoder == nil {
                let reader = try source.openEngineReader(interrupt: interrupt, trackLog: false)
                decoder = try OfflineVideoReader(reader, keyframesOnly: true)
            }
            guard let decoder else { return nil }
            let target = decoder.duration * Double(index) / Double(count)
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
