import Foundation

/// Every test owns a private directory. Only the generator executables see the system FFmpeg.
final class Fixtures: Sendable {
    let directory: URL

    init() throws {
        directory = URL.temporaryDirectory.appending(path: "psycho-frame-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    @discardableResult
    func write(_ name: String, _ text: String) throws -> URL {
        let url = directory.appending(path: name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @concurrent
    func run(_ program: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [program] + arguments
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FixtureError.failed(program, process.terminationStatus)
        }
    }

    @concurrent
    func make(_ name: String, _ arguments: [String]) async throws -> URL {
        try await run("ffmpeg", ["-loglevel", "error", "-nostdin", "-filter_threads", "1"] + arguments + ["-threads", "1", name])
        return directory.appending(path: name)
    }

    @concurrent
    func vfr() async throws -> URL {
        try await make("vfr.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=0.72",
            "-vf", #"setpts=PTS+2*gte(N\,2)+3*gte(N\,5)"#, "-fps_mode", "vfr",
            "-output_ts_offset", "1.25", "-c:v", "ffv1"
        ])
    }

    @concurrent
    func interlaced() async throws -> URL {
        try await make("fields.ts", [
            "-f", "lavfi", "-i",
            "nullsrc=size=128x128:rate=50:duration=1,geq=lum='if(mod(N,2),210,32)':cb=100:cr=160,tinterlace=mode=interleave_top,"
                + "setparams=field_mode=tff:color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=limited",
            "-c:v", "mpeg2video", "-flags", "+ilme+ildct", "-field_order", "tt", "-bf", "2",
            "-color_range", "tv", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"
        ])
    }

    @concurrent
    func tracks() async throws -> URL {
        let text = "1\n00:00:00,000 --> 00:00:00,500\nOne\n"
        try write("captions.srt", text)
        try write("movie.en.srt", text)
        try write("chapters.txt", """
            ;FFMETADATA1
            [CHAPTER]
            TIMEBASE=1/1000
            START=0
            END=500
            title=Opening
            [CHAPTER]
            TIMEBASE=1/1000
            START=500
            END=1000
            title=End
            """)
        let url = try await make("movie.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=24:duration=1",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=1",
            "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=1",
            "-i", "captions.srt", "-f", "ffmetadata", "-i", "chapters.txt",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-map_chapters", "4",
            "-c:v", "ffv1", "-pix_fmt", "yuv422p10le", "-color_range", "tv", "-colorspace", "bt709",
            "-color_primaries", "bt709", "-color_trc", "bt709", "-c:a", "flac", "-c:s", "srt",
            "-metadata:s:a:0", "language=eng", "-metadata:s:a:0", "title=Main",
            "-metadata:s:a:1", "language=jpn", "-metadata:s:a:1", "title=Commentary",
            "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", "title=Signs",
            "-disposition:a:0", "default", "-disposition:a:1", "0", "-disposition:s:0", "forced+default"
        ])
        // Set uncropped DisplayWidth/DisplayHeight to 640x288 (20:9 DAR on 160x96 coded => exact 4:3 PAR
        // under mpv/IINA semantics; post-crop 144x90 displays at 192x90 with 32:15 DAR).
        try await run("mkvpropedit", [
            "movie.mkv", "--edit", "track:v1", "--set", "pixel-crop-top=2", "--set", "pixel-crop-bottom=4",
            "--set", "pixel-crop-left=6", "--set", "pixel-crop-right=10",
            "--set", "display-width=640", "--set", "display-height=288",
            "--set", "color-primaries=1", "--set", "color-transfer-characteristics=1"
        ])
        return url
    }
}

private enum FixtureError: Error {
    case failed(String, Int32)
}
