import XCTest
@testable import Ping_Island

final class AntigravityTokenUsageTests: XCTestCase {
    func testModernAndLegacyOutputCountReasoningOnce() throws {
        let timestamp: UInt64 = 1_800_000_000
        let time = message(9, message(4, number(1, timestamp)))
        let common = number(2, 100) + number(3, 40) + number(5, 20) + number(9, 10)
        let modern = message(1, message(4, common + number(10, 29)) + time)
        let legacy = message(1, message(4, common)) + message(2, varint(4))
        let first = try XCTUnwrap(AntigravityTokenUsageLoader.decodeGenerationRow(modern).first)
        let second = try XCTUnwrap(AntigravityTokenUsageLoader.decodeGenerationRow(legacy, stepDates: [4: timestamp]).first)

        XCTAssertEqual(first.0, Date(timeIntervalSince1970: Double(timestamp)))
        XCTAssertEqual(first.1, AntigravityTokenTotals(input: 100, output: 29, cacheRead: 20, reasoning: 10))
        XCTAssertEqual(second.1, AntigravityTokenTotals(input: 100, output: 30, cacheRead: 20, reasoning: 10))
        XCTAssertEqual(second.1.processed, 160)
    }

    func testCorruptDataWithoutTimeDoesNotBecomeUsage() {
        XCTAssertTrue(AntigravityTokenUsageLoader.decodeGenerationRow(Data([10, 120, 1, 2])).isEmpty)
        XCTAssertTrue(AntigravityTokenUsageLoader.decodeGenerationRow(
            message(1, message(4, number(2, 40)))
        ).isEmpty)
    }

    private func number(_ field: UInt64, _ value: UInt64) -> Data {
        varint(field << 3) + varint(value)
    }

    private func message(_ field: UInt64, _ contents: Data) -> Data {
        varint((field << 3) | 2) + varint(UInt64(contents.count)) + contents
    }

    private func varint(_ integer: UInt64) -> Data {
        var value = integer
        var bytes = Data()
        while value > 0x7f {
            bytes.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        bytes.append(UInt8(value))
        return bytes
    }
}
