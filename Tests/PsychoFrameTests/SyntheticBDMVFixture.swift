import Foundation

/// A decrypted Blu-ray folder: three system-ffmpeg 192-byte m2ts clips plus hand-written binary
/// `.mpls` and `.clpi` files.
///
/// - Clips `00001` and `00003` start at PTS 2.0 s, clip `00002` at 10.0 s. Each is 3 s of 320x180
///   H.264 at 24 fps (GOP 12, two B-frames), 24-bit mono LPCM (PID 0x1100, stored with the Blu-ray
///   pad channel) and stereo AC-3 (0x1101).
/// - `00001.mpls`: PlayItems `00001` [2 s, 5 s) and `00002` [10 s, 13 s), 6 s on the timeline,
///   entry marks at 0, 1.5, 3.0 and 4.5 s, STN video, LPCM `eng`, AC-3 `jpn`, PGS `fra`.
/// - `00002.mpls`: a 1 s stub of `00001`. `00003.mpls`: a duplicate of `00001.mpls`.
/// - `00004.mpls`: like `00001.mpls`, but its first PlayItem is multi-angle (angle 2 is `00003`).
final class SyntheticBDMVFixture: Sendable {
    let rootDirectory: URL
    let discRootURL: URL
    let bdmvURL: URL

    static let videoPID = 0x1011
    static let lpcmPID = 0x1100
    static let ac3PID = 0x1101
    static let pgsPID = 0x1200
    /// Chapter starts on the 00001 timeline, 90 kHz.
    static let chapterStarts: [Int64] = [0, 135_000, 270_000, 405_000]
    static let playlistTicks: Int64 = 540_000

    private struct Item {
        let clips: [String]
        let inTime: UInt32
        let outTime: UInt32
    }

    /// - Parameter lowercase: lower-case folder names (`bdmv/playlist`) with upper-case extensions.
    init(discName: String = "SYNTHETIC_BD", lowercase: Bool = false) async throws {
        rootDirectory = URL.temporaryDirectory.appending(path: "psycho-frame-bdmv-\(UUID().uuidString)", directoryHint: .isDirectory)
        discRootURL = rootDirectory.appending(path: discName, directoryHint: .isDirectory)
        bdmvURL = discRootURL.appending(path: lowercase ? "bdmv" : "BDMV", directoryHint: .isDirectory)
        do {
            try await build(lowercase: lowercase)
        } catch {
            try? FileManager.default.removeItem(at: rootDirectory)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    private func folder(_ name: String, lowercase: Bool) -> URL {
        bdmvURL.appending(path: lowercase ? name.lowercased() : name, directoryHint: .isDirectory)
    }

    func clipURL(_ clip: String) -> URL {
        let stream = (try? FileManager.default.contentsOfDirectory(at: bdmvURL, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent.lowercased() == "stream" } ?? bdmvURL.appending(path: "STREAM")
        let files = (try? FileManager.default.contentsOfDirectory(at: stream, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.deletingPathExtension().lastPathComponent == clip } ?? stream.appending(path: "\(clip).m2ts")
    }

    func playlistURL(_ id: Int) -> URL {
        let playlist = (try? FileManager.default.contentsOfDirectory(at: bdmvURL, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent.lowercased() == "playlist" } ?? bdmvURL.appending(path: "PLAYLIST")
        let name = String(format: "%05d", id)
        let files = (try? FileManager.default.contentsOfDirectory(at: playlist, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.deletingPathExtension().lastPathComponent == name } ?? playlist.appending(path: "\(name).mpls")
    }

    /// Sets the TS scrambling bits on every payload packet of clip `00001`, as an AACS or BD+
    /// protected clip would look without decryption.
    func scrambleFirstClip() throws {
        let url = clipURL("00001")
        var bytes = [UInt8](try Data(contentsOf: url))
        var offset = 0
        while offset + 192 <= bytes.count {
            if bytes[offset + 4] == 0x47, bytes[offset + 7] & 0x10 != 0 { bytes[offset + 7] |= 0x80 }
            offset += 192
        }
        try Data(bytes).write(to: url)
    }

    private func build(lowercase: Bool) async throws {
        let files = FileManager.default
        let stream = folder("STREAM", lowercase: lowercase)
        let playlist = folder("PLAYLIST", lowercase: lowercase)
        let clipInfo = folder("CLIPINF", lowercase: lowercase)
        for url in [stream, playlist, clipInfo] { try files.createDirectory(at: url, withIntermediateDirectories: true) }
        let clipExtension = lowercase ? "M2TS" : "m2ts"
        let clips: [(name: String, offset: Int, pattern: String)] = [("00001", 2, "testsrc2"), ("00002", 10, "testsrc2"), ("00003", 2, "testsrc")]
        for clip in clips {
            try Self.makeClip(stream.appending(path: "\(clip.name).\(clipExtension)"), offset: clip.offset, pattern: clip.pattern)
            let start = UInt32(clip.offset * 45_000)
            try Self.clpi(start: start, end: start + 135_000).write(to: clipInfo.appending(path: "\(clip.name).\(lowercase ? "CLPI" : "clpi")"))
        }
        let main = [Item(clips: ["00001"], inTime: 90_000, outTime: 225_000), Item(clips: ["00002"], inTime: 450_000, outTime: 585_000)]
        let marks: [(item: Int, time: UInt32)] = [(0, 90_000), (0, 157_500), (1, 450_000), (1, 517_500)]
        let playlistExtension = lowercase ? "MPLS" : "mpls"
        try Self.mpls(main, marks: marks).write(to: playlist.appending(path: "00001.\(playlistExtension)"))
        try Self.mpls([Item(clips: ["00001"], inTime: 90_000, outTime: 135_000)], marks: [(0, 90_000)])
            .write(to: playlist.appending(path: "00002.\(playlistExtension)"))
        try Self.mpls(main, marks: marks).write(to: playlist.appending(path: "00003.\(playlistExtension)"))
        let angles = [Item(clips: ["00001", "00003"], inTime: 90_000, outTime: 225_000), main[1]]
        try Self.mpls(angles, marks: marks).write(to: playlist.appending(path: "00004.\(playlistExtension)"))
    }

    private static func makeClip(_ url: URL, offset: Int, pattern: String) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [
            "ffmpeg", "-loglevel", "error", "-nostdin", "-y", "-filter_threads", "1",
            "-f", "lavfi", "-i", "\(pattern)=size=320x180:rate=24:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000:duration=3",
            "-map", "0:v", "-map", "1:a", "-map", "2:a",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "12", "-bf", "2", "-pix_fmt", "yuv420p",
            "-c:a:0", "pcm_bluray", "-sample_fmt:a:0", "s32", "-c:a:1", "ac3", "-ac:a:1", "2", "-b:a:1", "96k",
            "-f", "mpegts", "-mpegts_m2ts_mode", "1", "-muxdelay", "0", "-muxpreload", "0",
            "-streamid", "0:\(videoPID)", "-streamid", "1:\(lpcmPID)", "-streamid", "2:\(ac3PID)",
            "-output_ts_offset", "\(offset)", "-threads", "1", url.path(percentEncoded: false),
        ]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "SyntheticBDMVFixture", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "ffmpeg m2ts generation failed with status \(process.terminationStatus)",
            ])
        }
    }

    // MARK: Binary writers (big-endian)

    private static func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
    private static func u32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    private static func mpls(_ items: [Item], marks: [(item: Int, time: UInt32)]) -> Data {
        var list: [UInt8] = [0, 0] + u16(items.count) + u16(0)
        for item in items {
            var body = Array(item.clips[0].utf8) + Array("M2TS".utf8)
            body += u16(item.clips.count > 1 ? 0x0010 | 0x01 : 0x01) + [0]
            body += u32(item.inTime) + u32(item.outTime)
            body += [UInt8](repeating: 0, count: 8) + [0, 0] + u16(0)
            if item.clips.count > 1 {
                body += [UInt8(item.clips.count), 0]
                for clip in item.clips.dropFirst() { body += Array(clip.utf8) + Array("M2TS".utf8) + [0] }
            }
            body += stn()
            list += u16(body.count) + body
        }
        let appInfo: [UInt8] = u32(14) + [UInt8](repeating: 0, count: 14)
        let listStart = 40 + appInfo.count
        let playList = u32(UInt32(list.count)) + list
        let markStart = listStart + playList.count
        var markBody = u16(marks.count)
        for mark in marks {
            markBody += [0, 0x01] + u16(mark.item) + u32(mark.time) + u16(0xFFFF) + u32(0)
        }
        let markTable = u32(UInt32(markBody.count)) + markBody
        var header = Array("MPLS0200".utf8) + u32(UInt32(listStart)) + u32(UInt32(markStart)) + u32(0)
        header += [UInt8](repeating: 0, count: 20)
        return Data(header + appInfo + playList + markTable)
    }

    private static func stn() -> [UInt8] {
        func entry(_ pid: Int) -> [UInt8] { [9, 0x01] + u16(pid) + [UInt8](repeating: 0, count: 6) }
        var body: [UInt8] = [0, 0, 1, 2, 1, 0, 0, 0, 0, 0] + [0, 0, 0, 0]
        body += entry(videoPID) + [5, 0x1B, 0x61, 0, 0, 0]
        body += entry(lpcmPID) + [5, 0x80, 0x11] + Array("eng".utf8)
        body += entry(ac3PID) + [5, 0x81, 0x31] + Array("jpn".utf8)
        body += entry(pgsPID) + [5, 0x90] + Array("fra".utf8) + [0]
        return u16(body.count) + body
    }

    private static func clpi(start: UInt32, end: UInt32) -> Data {
        let clipInfo: [UInt8] = u32(0)
        let sequenceStart = 40 + clipInfo.count
        let sequence: [UInt8] = u32(22) + [0, 1] + u32(0) + [1, 0] + u16(0x1001) + u32(0) + u32(start) + u32(end)
        var header = Array("HDMV0200".utf8) + u32(UInt32(sequenceStart))
        header += u32(UInt32(sequenceStart + sequence.count)) + u32(0) + u32(0) + u32(0)
        header += [UInt8](repeating: 0, count: 12)
        return Data(header + clipInfo + sequence)
    }
}
