import Foundation
import PsychoFramePlacebo
import Testing

@Suite(.serialized)
struct PlaceboSpikeTests {
    @Test func integerPassthroughAndOneCode() async throws {
        let frame = try await PlaceboSpikeRenderer().passthrough()
        #expect(frame.downloads == 1)
        print(frame.metrics)
    }

    @Test func materializedPrecision() async throws {
        print(try await PlaceboSpikeRenderer().precision())
    }

    @Test(arguments: [false, true])
    func singleReadbackPQ(ultraHD: Bool) async throws {
        let sample = try await PlaceboSpikeRenderer().ramp(ultraHD: ultraHD)
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try sample.verifyRamp(png: file)
        print(sample.height, sample.metrics)
    }

    @Test func measurableFEL() async throws {
        print(try await PlaceboSpikeRenderer().dolbyVision())
    }

    @Test func debandDeterminism() async throws {
        let hash = try await PlaceboSpikeRenderer().debandMatrix()
        let child = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let value = try await PlaceboSpikeRenderer().debandHash()
            FileHandle.standardOutput.write(Data(value.utf8))
        }
        #expect(String(decoding: child.standardOutputContent, as: UTF8.self) == hash)
    }
}
