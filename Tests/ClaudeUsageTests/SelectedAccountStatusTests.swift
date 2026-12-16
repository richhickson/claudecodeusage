import XCTest
@testable import ClaudeUsage

final class SelectedAccountStatusTests: XCTestCase {
    private func usage(session: Double = 1, weekly: Double = 0, model: Double = 0) -> UsageData {
        UsageData(sessionUtilization: session, sessionResetsAt: nil,
                  weeklyUtilization: weekly, weeklyResetsAt: nil,
                  sonnetUtilization: nil, sonnetResetsAt: nil,
                  modelLimits: [ModelLimit(name: "Model", utilization: model, resetsAt: nil)],
                  extraUsageEnabled: false, extraUsageMonthlyLimit: nil, extraUsageUsedCredits: nil)
    }

    @MainActor
    func testOtherAccountsDoNotChangeSelectedAccountColour() async {
        let manager = UsageManager()
        manager.profiles = [ClaudeProfile(service: "low", label: "Low", usage: usage()),
                            ClaudeProfile(service: "high", label: "High", usage: usage(session: 100))]
        manager.usage = usage()
        XCTAssertEqual(manager.maxUtilization, 1)
        XCTAssertEqual(manager.statusEmoji, "🟢")
        manager.usage = usage(session: 100)
        XCTAssertEqual(manager.maxUtilization, 100)
        XCTAssertEqual(manager.statusEmoji, "🔴")
        manager.usage = nil
        XCTAssertEqual(manager.maxUtilization, 0)
        XCTAssertEqual(manager.statusEmoji, "❓")
    }

    @MainActor
    func testSelectedAccountWeeklyAndModelLimitsStillAffectColour() async {
        let manager = UsageManager()
        manager.usage = usage(weekly: 95)
        XCTAssertEqual(manager.maxUtilization, 95)
        XCTAssertEqual(manager.statusEmoji, "🔴")
        manager.usage = usage(model: 85)
        XCTAssertEqual(manager.maxUtilization, 85)
        XCTAssertEqual(manager.statusEmoji, "🟡")
    }
}

final class DesktopProfileFoldTests: XCTestCase {
    private func usage(session: Double = 1) -> UsageData {
        UsageData(sessionUtilization: session, sessionResetsAt: nil,
                  weeklyUtilization: 0, weeklyResetsAt: nil,
                  sonnetUtilization: nil, sonnetResetsAt: nil,
                  modelLimits: [],
                  extraUsageEnabled: false, extraUsageMonthlyLimit: nil, extraUsageUsedCredits: nil)
    }

    func testDesktopDroppedWhenKeychainAccountWorks() {
        let keychain = ClaudeProfile(service: "Claude Code-credentials", label: "a@b.com",
                                     email: "a@b.com", usage: usage(), error: nil)
        let desktop = ClaudeProfile(service: "Claude Desktop", label: "Claude Desktop",
                                    email: "a@b.com", usage: usage(session: 2), error: nil)
        let fold = UsageManager.foldDesktopProfile(desktop, into: [keychain])
        XCTAssertEqual(fold.profiles.count, 1)
        XCTAssertFalse(fold.usedDesktopReading)
        XCTAssertEqual(fold.profiles[0].usage?.sessionUtilization, 1)
    }

    func testDesktopHealsExpiredKeychainLoginOfSameAccount() {
        let keychain = ClaudeProfile(service: "Claude Code-credentials", label: "a@b.com",
                                     email: "a@b.com", usage: nil,
                                     error: "Authentication expired. Run 'claude' to re-authenticate.")
        let desktop = ClaudeProfile(service: "Claude Desktop", label: "Claude Desktop",
                                    email: "a@b.com", usage: usage(session: 42), error: nil)
        let fold = UsageManager.foldDesktopProfile(desktop, into: [keychain])
        XCTAssertEqual(fold.profiles.count, 1)
        XCTAssertTrue(fold.usedDesktopReading)
        XCTAssertEqual(fold.profiles[0].usage?.sessionUtilization, 42)
        XCTAssertNil(fold.profiles[0].error)
        XCTAssertEqual(fold.profiles[0].service, "Claude Code-credentials")
    }

    func testDesktopOnlyAccountAppendedWithLabel() {
        let keychain = ClaudeProfile(service: "Claude Code-credentials", label: "a@b.com",
                                     email: "a@b.com", usage: usage(), error: nil)
        let desktop = ClaudeProfile(service: "Claude Desktop", label: "Claude Desktop",
                                    email: "c@d.com", usage: usage(session: 7), error: nil)
        let fold = UsageManager.foldDesktopProfile(desktop, into: [keychain])
        XCTAssertEqual(fold.profiles.count, 2)
        XCTAssertTrue(fold.usedDesktopReading)
        XCTAssertEqual(fold.profiles[1].label, "c@d.com (Desktop)")
    }

    func testErroredDesktopWithoutEmailStillAppears() {
        let fold = UsageManager.foldDesktopProfile(
            ClaudeProfile(service: "Claude Desktop", label: "Claude Desktop",
                          email: nil, usage: nil, error: "Claude Desktop login didn't work."),
            into: [])
        XCTAssertEqual(fold.profiles.count, 1)
        XCTAssertFalse(fold.usedDesktopReading)
    }
}
