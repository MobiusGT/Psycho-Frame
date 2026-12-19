import Foundation
import Testing
@testable import PsychoFrame

struct TimecodeTests {
    @Test func dropBoundaries() throws {
        let cases: [(Int64, RationalFrameRate, String)] = [
            (1_799, .fps29_97, "00:00:59;29"), (1_800, .fps29_97, "00:01:00;02"),
            (17_981, .fps29_97, "00:09:59;29"), (17_982, .fps29_97, "00:10:00;00"),
            (107_892, .fps29_97, "01:00:00;00"), (3_599, .fps59_94, "00:00:59;59"),
            (3_600, .fps59_94, "00:01:00;04"), (35_964, .fps59_94, "00:10:00;00"),
            (215_784, .fps59_94, "01:00:00;00")
        ]
        for (index, rate, label) in cases {
            let code = try #require(Timecode(frameNumber: index, rate: rate, dropFrame: true))
            #expect(code.description == label)
            #expect(Timecode(label, rate: rate)?.frameNumber == index)
        }
    }

    @Test func strictParsing() {
        for bad in ["00:01:00;00", "00:01:00;01", "00:00:00;30", "00:60:00;00", "00:00:60;00",
                    "0:00:00;00", "00:00:00.00", "00:00:00:0x", "00:00:00:00 "] {
            #expect(Timecode(bad, rate: .fps29_97) == nil)
        }
        #expect(Timecode("00:01:00;03", rate: .fps59_94) == nil)
        #expect(Timecode("00:00:00;00", rate: .fps30) == nil)
        #expect(Timecode(frameNumber: -1, rate: .fps24) == nil)
        #expect(Timecode(frameNumber: 1, rate: .init(1, 0)) == nil)
    }

    @Test func startOffsetAndTime() throws {
        let code = try #require(Timecode(frameNumber: 1_800, rate: .fps29_97, startTimecode: "01:00:00;00"))
        #expect(code.description == "01:01:00;02")
        #expect(Timecode(code.description, rate: .fps29_97, startFrame: 107_892) == code)
        #expect(code.rationalTime.timebase == Rational(1_001, 30_000))
        #expect(code.rationalTime.rawPTS == 1_800)
        #expect(Timecode(time: .init(rawPTS: 60_060, timebase: Rational(1, 1_000)), rate: .fps29_97)?.frameNumber == 1_800)
        #expect(Timecode(time: .init(rawPTS: 1, timebase: Rational(1, 1_000)), rate: .fps24) == nil)
        #expect(try JSONDecoder().decode(Timecode.self, from: JSONEncoder().encode(code)) == code)
    }

    @Test func longRoundTrips() throws {
        let rates: [RationalFrameRate] = [.fps23_976, .fps24, .fps25, .fps29_97, .fps30, .fps50, .fps59_94, .fps60, .init(48)]
        for rate in rates {
            for index in stride(from: Int64(0), through: 250_000, by: 997) {
                let code = try #require(Timecode(frameNumber: index, rate: rate))
                #expect(Timecode(code.description, rate: rate) == code)
                if rate == .fps29_97 || rate == .fps59_94 {
                    let drop = try #require(Timecode(frameNumber: index, rate: rate, dropFrame: true))
                    #expect(Timecode(drop.description, rate: rate) == drop)
                }
            }
        }
        #expect(Timecode(frameNumber: 86_400, rate: .fps23_976)?.description == "01:00:00:00")
    }
}
