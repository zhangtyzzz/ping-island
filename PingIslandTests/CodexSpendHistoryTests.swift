import XCTest
@testable import Ping_Island

final class CodexSpendHistoryTests: XCTestCase {
    func testPricesRequestsOnceByLocalDayAndModel() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let thread = "00000000-0000-4000-8000-000000000001"
        let child = "00000000-0000-4000-8000-000000000002"
        let short = #"{"input_tokens":100000,"cached_input_tokens":90000,"output_tokens":1000}"#
        let long = #"{"input_tokens":1000000,"cached_input_tokens":900000,"output_tokens":20000}"#
        let mirroredTotal = #"{"input_tokens":1100000,"cached_input_tokens":990000,"output_tokens":21000}"#
        let first = """
        {"timestamp":"2026-06-03T03:00:00Z","type":"token_usage_record","payload":{"thread_id":"\(thread)","response_id":"first","model":"gpt-6.2-sol","usage":\(short),"thread_token_usage":\(short)}}
        """
        let mirror = """
        {"timestamp":"2026-06-03T03:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":\(mirroredTotal),"last_token_usage":\(short)}}}
        """
        let legacy = """
        {"timestamp":"2026-06-02T03:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":\(long),"last_token_usage":\(long)}}}
        """
        let parentRows = [
            #"{"type":"turn_context","payload":{"model":"gpt-6.2-sol"}}"#,
            legacy, legacy, first, mirror, first
        ].joined(separator: "\n")
        try (parentRows + "\n").write(to: sessions.appendingPathComponent("rollout-\(thread).jsonl"),
                                         atomically: true, encoding: .utf8)
        let childRows = """
        {"type":"session_meta","payload":{"id":"\(child)","parent_thread_id":"\(thread)"}}
        \(legacy)
        \(first)
        \(mirror)

        """
        try childRows.write(to: sessions.appendingPathComponent("rollout-\(child).jsonl"),
                            atomically: true, encoding: .utf8)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-06-03T08:00:00Z"))
        let history = await CodexSpendHistoryLoader(home: home).load(now: now, calendar: calendar)
        let today = try XCTUnwrap(history?.days["2026-06-03"])
        let yesterday = try XCTUnwrap(history?.days["2026-06-02"])
        XCTAssertEqual(today.totals.input, 10_000)
        XCTAssertEqual(today.totals.cacheRead, 90_000)
        XCTAssertEqual(today.totals.processedTotal, 101_000)
        XCTAssertEqual(today.estimatedUSD, 0.039, accuracy: 0.000_001)
        XCTAssertEqual(yesterday.estimatedUSD, 0.88, accuracy: 0.000_001)
    }

    func testAntigravityChargesReasoningOnceAtModelOutputRate() throws {
        let totals = AntigravityTokenTotals(input: 100_000, output: 5_000, cacheRead: 1_000_000, reasoning: 5_000)
        let usd = try XCTUnwrap(AgentUsageCostEstimator.antigravityUSD(for: totals, model: "gemini-flash-worker-agy"))
        XCTAssertEqual(usd, 0.30, accuracy: 0.000_001)
        XCTAssertNil(AgentUsageCostEstimator.antigravityUSD(for: totals, model: "unknown"))
    }

    func testReadsCompressedArchivesWithoutAnExternalProgram() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archives = home.appendingPathComponent("archived_sessions")
        try FileManager.default.createDirectory(at: archives, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // One synthetic GPT-6.2 Sol request with 500k input, 490k cached and 1k output.
        let fixture = "KLUv/QRYtQQAQkogHmBHrAOwvu8eaaZN28IVKA5BBzDbhaHUMSBD4NOCAYPnef4Pk3kBBdUWYYsZ/f8B1FJNBi7OjtrIaQscwuKyujm1cnlQbjRy8mQiCEaa8LA62fYUO+q2XtIsaOQWH9uo9liSUcsSvGn1wmYaeeDX4VpcoHgyngzihNVQWVOu4qadBgA6+QADBlSGNKRT4Q6exDQDyyJ9lg=="
        let data = try XCTUnwrap(Data(base64Encoded: fixture))
        try data.write(to: archives.appendingPathComponent("rollout-00000000-0000-4000-8000-000000000003.jsonl.zst"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-06-03T08:00:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let history = await CodexSpendHistoryLoader(home: home).load(now: now, calendar: calendar)
        let usage = try XCTUnwrap(history?.days["2026-06-03"])
        XCTAssertEqual(usage.totals.processedTotal, 501_000)
        XCTAssertEqual(usage.estimatedUSD, 0.153, accuracy: 0.000_001)
    }
}
