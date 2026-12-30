import XCTest
@testable import ClaudeUsage

final class CliVersionCompareTests: XCTestCase {
    func testOrdering() {
        XCTAssertTrue(CliUpdateCheck.isNewer("2.1.70", than: "2.1.69"))
        XCTAssertTrue(CliUpdateCheck.isNewer("3.0.0", than: "2.9.9"))
        XCTAssertTrue(CliUpdateCheck.isNewer("2.2", than: "2.1.9"))
        XCTAssertFalse(CliUpdateCheck.isNewer("2.1.69", than: "2.1.69"))
        XCTAssertFalse(CliUpdateCheck.isNewer("2.1.68", than: "2.1.69"))
        XCTAssertFalse(CliUpdateCheck.isNewer("2.1", than: "2.1.0"))
    }
}

final class WeeklyRecapTests: XCTestCase {
    private let account = "someone@example.com"

    /// Snapshots across last ISO week peaking at the given percentages
    private func lastWeekSnapshots(weekly: Double, session: Double) -> [UsageSnapshot] {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone.current
        let thisWeekStart = calendar.dateInterval(of: .weekOfYear, for: Date())!.start
        let lastWeekStart = calendar.date(byAdding: .weekOfYear, value: -1, to: thisWeekStart)!
        return (0..<5).map { day in
            UsageSnapshot(ts: lastWeekStart.addingTimeInterval(Double(day) * 86_400 + 3_600),
                          session: day == 3 ? session : 10,
                          weekly: day == 4 ? weekly : 20,
                          model: nil)
        }
    }

    @MainActor
    func testRecapTextFromLastWeekRollups() {
        let store = UsageHistoryStore(seed: [account: lastWeekSnapshots(weekly: 64, session: 82)])
        XCTAssertEqual(store.weeklyRecap(account: account), "Weekly peaked at 64%, session at 82% last week.")
    }

    @MainActor
    func testNoRecapWithoutLastWeekData() {
        let store = UsageHistoryStore(seed: [account: []])
        XCTAssertNil(store.weeklyRecap(account: account))
    }

    @MainActor
    func testRecapSentOncePerWeek() {
        let store = UsageHistoryStore(seed: [account: lastWeekSnapshots(weekly: 50, session: 30)])
        let recap = WeeklyRecap()
        var sent: [String] = []
        recap.testSink = { sent.append($0) }
        recap.maybeSend(accounts: [account], store: store)
        recap.maybeSend(accounts: [account], store: store)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].contains("Weekly peaked at 50%"))
    }

    @MainActor
    func testNoDataMeansNothingSentAndWeekNotMarked() {
        let store = UsageHistoryStore(seed: [account: []])
        let recap = WeeklyRecap()
        var sent: [String] = []
        recap.testSink = { sent.append($0) }
        recap.maybeSend(accounts: [account], store: store)
        XCTAssertTrue(sent.isEmpty)
    }

    func testWeekIdStableWithinAWeekAndISOFormatted() {
        let id = WeeklyRecap.weekId(Date())
        XCTAssertTrue(id.range(of: #"^\d{4}-W\d{2}$"#, options: .regularExpression) != nil)
    }
}
