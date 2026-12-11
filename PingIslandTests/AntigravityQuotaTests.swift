import XCTest
@testable import Ping_Island

final class AntigravityQuotaTests: XCTestCase {
    func testHeadlessUsageKeepsSeparateBucketsAndDropsUnknownPercentages() throws {
        let raw = """
        {"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.81},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.60}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.40},
            {"id":"3p-5h","window":"5h","remaining_fraction":true}]}]}}}
        """
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = try XCTUnwrap(AntigravityQuotaLoader.decode(raw, now: now))
        let providers = UsageSummaryPresenter.providers(
            claudeSnapshot: nil, codexSnapshot: nil, antigravitySnapshot: snapshot, mode: .remaining, now: now
        )
        let provider = try XCTUnwrap(providers.first)
        XCTAssertEqual(provider.windows.map(\.remainingPercentage), [81, 60, 40])
        XCTAssertEqual(provider.windows.map(\.groupTitle), ["Gemini", "Gemini", "Claude / GPT"])
        XCTAssertEqual(provider.windows.map(\.label), ["7d", "5h", "7d"])
        XCTAssertEqual(UsageSummaryPresenter.preferredBatteryWindow(for: provider)?.id, "antigravity-3p-weekly")
        XCTAssertTrue(snapshot.currentWindows(at: now.addingTimeInterval(901)).isEmpty)
    }

    func testCLIArgumentsUseDocumentedReadOnlyQuotaCommands() {
        XCTAssertNil(AntigravityQuotaLoader.usageArguments(for: "1.2.0"))
        XCTAssertTrue(AntigravityQuotaLoader.usageArguments(for: "1.3.3")?.contains("/usage") == true)
        XCTAssertTrue(AntigravityQuotaLoader.usageArguments(for: "1.5.22")?.contains("usage") == true)
    }
}
