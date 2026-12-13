import Foundation

struct HarnessError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum Fixtures {
    static func script(_ cues: [String]) -> String {
        let lines = cues.map { "Dialogue: 0,0:00:00.00,0:00:05.00,Default,,0,0,0,,\($0)" }
        return """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 640
        PlayResY: 360
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,36,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,20,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        \(lines.joined(separator: "\n"))

        """
    }

    @concurrent static func generate(in folder: URL) async throws {
        try run("ffmpeg", [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=3",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=3",
            "-map", "0:v", "-vf", "setsar=4/3", "-c:v", "libx264", "-threads", "1", "-g", "25", "-bf", "0", "grid.mkv",
            "-map", "1:a", "-c:a", "pcm_s16le", "tone.mka"
        ], in: folder)
        try run("mkvpropedit", ["grid.mkv", "--edit", "track:v1", "--set", "pixel-crop-left=8"], in: folder)
    }

    private static func run(_ name: String, _ args: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [name] + args
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw HarnessError("\(name) failed (\(process.terminationStatus)). Check PATH and encoder support.")
        }
    }
}
