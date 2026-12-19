import SwiftUI

@main
@MainActor
enum Entry {
    static let usage = "Usage: PsychoFrameHarness [--self-test | --smoke-test <media>] [--json <file>] | --snapshot <dir> | [<media>...]"
        + " | --placebo-spike [--deband-hash-only]"

    static func main() {
        var args = Array(CommandLine.arguments.dropFirst())
        // `--` selects a headless mode. Anything else (no arguments, LaunchServices or AppKit
        // `-Key value` pairs, media paths) starts the window, opening the paths that exist.
        guard args.first?.hasPrefix("--") == true else {
            HarnessDelegate.launchURLs = args.filter { !$0.hasPrefix("-") && FileManager.default.fileExists(atPath: $0) }
                .map { URL(filePath: $0) }
            HarnessApp.main()
            return
        }
        Task {
            do {
                let mode = args.removeFirst()
                if mode == "--placebo-spike", args.isEmpty || args == ["--deband-hash-only"] {
                    try await PlaceboSpike.run(hashOnly: !args.isEmpty)
                    exit(0)
                }
                if mode == "--snapshot", args.count == 1 {
                    try await Snapshots.write(to: URL(filePath: args[0], directoryHint: .isDirectory))
                    exit(0)
                }
                var json: URL?
                if args.count >= 2, args[args.count - 2] == "--json" {
                    json = URL(filePath: args.removeLast())
                    args.removeLast()
                }
                guard (mode == "--self-test" && args.isEmpty) || (mode == "--smoke-test" && args.count == 1) else {
                    throw HarnessError(usage)
                }
                let media = args.first.map { URL(filePath: $0) }
                if let media, let json, media.resolvingSymlinksInPath() == json.resolvingSymlinksInPath() {
                    throw HarnessError("The JSON report needs its own output file.")
                }
                let suite = Verification(mode: mode) { check in
                    FileHandle.standardOutput.write(Data((check.line + "\n").utf8))
                }
                let report = await suite.run(media: media)
                print(report.summary)
                if let json {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try encoder.encode(report).write(to: json, options: .atomic)
                }
                exit(report.passed ? 0 : 1)
            } catch {
                FileHandle.standardError.write(Data("FAIL  \(error)\n".utf8))
                exit(1)
            }
        }
        RunLoop.main.run()
    }
}
