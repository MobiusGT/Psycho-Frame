import Foundation
import ReelCore
import ReelEngine

/// Confined to the subtitle actor. Pull only buffered VobSub packets during rendering.
/// A sparse forced track must never cause a second demuxer to scan the entire title.
final class DVDSubtitleStream {
    private let packets: PacketStore
    private let decoder: SubtitleDecoder
    let source: MediaSource
    let cssPath: URL?
    let origin: MediaTime
    var streamIndex: Int { decoder.streamIndex }
    private var cursor: PacketStore.Cursor
    private var timeline = BitmapSubtitleTimeline()

    init(packets: PacketStore, parameters: CodecParameters, origin: MediaTime, source: MediaSource, cssPath: URL?) throws {
        self.source = source
        self.cssPath = cssPath
        self.packets = packets
        self.origin = max(.zero, origin)
        decoder = try SubtitleDecoder(parameters: parameters)
        cursor = packets.audioCursor(streamIndex: parameters.streamIndex, at: .zero)
    }

    func readAvailable() -> BitmapSubtitleTimeline {
        while !Task.isCancelled {
            switch packets.next(&cursor) {
            case .packet(let packet):
                guard var set = try? decoder.decodeBitmap(packet) else { continue }
                if set.start >= origin {
                    set.start -= origin
                    set.end = set.end.map { max(set.start, $0 - origin) }
                }
                timeline.insert(set)
            case .invalidated:
                cursor = packets.audioCursor(streamIndex: decoder.streamIndex, at: .zero)
                timeline = BitmapSubtitleTimeline()
            case .needMore, .endOfStream:
                timeline.prune(before: packets.playhead - packets.limits.behind - origin)
                return timeline
            }
        }
        return timeline
    }
}
