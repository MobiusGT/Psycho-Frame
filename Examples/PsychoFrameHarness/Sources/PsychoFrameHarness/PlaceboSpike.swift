import Foundation
import PsychoFramePlacebo

enum PlaceboSpike {
    private static func output(_ executable: URL, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw HarnessError("Failed to run \(executable.lastPathComponent)") }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func run(hashOnly: Bool) async throws {
        let renderer = try PlaceboSpikeRenderer()
        if hashOnly {
            print(try await renderer.debandHash())
            return
        }
        let sysctl = URL(filePath: "/usr/sbin/sysctl")
        print("host", try output(sysctl, ["-n", "hw.model"]), try output(sysctl, ["-n", "machdep.cpu.brand_string"]))
        print(try output(URL(filePath: "/usr/bin/sw_vers"), []))
        print("device", renderer.device)
        let baseline = try await renderer.passthrough()
        guard baseline.compileMS > 0 else { throw HarnessError("Missing first shader compilation timing") }
        print(String(format: "cold init=%.3f ms", renderer.coldMS), "10-bit exact +1 PASS", baseline.metrics)
        print("precision", try await renderer.precision())
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for ultraHD in [false, true] {
            let sample = try await renderer.ramp(ultraHD: ultraHD)
            try sample.verifyRamp(png: directory.appending(path: "pq-\(sample.height).png"))
            print("PQ spline 100 nits \(sample.width)x\(sample.height) black/monotonic Metal/PNG PASS",
                  "downloads=\(sample.downloads)", sample.metrics)
        }
        print("DoVi", try await renderer.dolbyVision())
        let hash = try await renderer.debandMatrix()
        guard let executable = Bundle.main.executableURL,
              try output(executable, ["--placebo-spike", "--deband-hash-only"]) == hash else {
            throw HarnessError("Fresh process SHA-256 mismatch")
        }
        print("placebo.Deband threshold=48/16.384 grain=32/8.192 RGB index=frame%256",
              "repeat=PASS seek=PASS fresh=PASS eviction+pl_renderer_reset=PASS",
              "restart=PASS SHA256=\(hash)")
        print(String(format: "peak RSS=%.2f MB", PlaceboSpikeRenderer.peakMB))
    }
}
