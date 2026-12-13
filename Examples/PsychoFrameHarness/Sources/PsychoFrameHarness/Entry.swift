import SwiftUI

@main
@MainActor
enum Entry {
    static func main() {
        var args = Array(CommandLine.arguments.dropFirst())
        guard !args.isEmpty else { HarnessApp.main(); return }
        Task {
            do {
                let mode = args.removeFirst()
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
                    throw HarnessError("Usage: PsychoFrameHarness [--self-test | --smoke-test <media>] [--json <file>] | --snapshot <dir>")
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
