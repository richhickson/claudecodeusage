import XCTest
import CommonCrypto
@testable import ClaudeUsage

/// Tests for the features adopted from community forks in v1.21:
/// 429 header fallback (owenjohnson), threshold alerts (telno),
/// Claude Desktop credential parsing (telno).
final class ForkAdoptionsTests: XCTestCase {

    // MARK: 429 rate-limit header fallback

    private func response(status: Int, headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!,
                        statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testUsageParsedFromRateLimitHeadersAt100Percent() {
        let reset = Date().addingTimeInterval(7200).timeIntervalSince1970
        let usage = UsageManager.usageFromRateLimitHeaders(response(status: 429, headers: [
            "anthropic-ratelimit-unified-5h-utilization": "1.0",
            "anthropic-ratelimit-unified-5h-reset": String(Int(reset)),
            "anthropic-ratelimit-unified-7d-utilization": "0.62",
        ]))
        XCTAssertNotNil(usage)
        XCTAssertEqual(usage!.sessionUtilization, 100)
        XCTAssertEqual(usage!.weeklyUtilization, 62, accuracy: 0.01)
        XCTAssertTrue(usage!.hasSessionLimit)
        XCTAssertEqual(usage!.sessionResetsAt!.timeIntervalSince1970, reset, accuracy: 1)
    }

    func testNoHeadersMeansNoFallbackUsage() {
        XCTAssertNil(UsageManager.usageFromRateLimitHeaders(response(status: 429, headers: [:])))
    }

    func testHeaderFallbackWithoutSessionLimitStaysUltraFriendly() {
        let usage = UsageManager.usageFromRateLimitHeaders(response(status: 429, headers: [
            "anthropic-ratelimit-unified-7d-utilization": "0.995",
        ]))
        XCTAssertNotNil(usage)
        XCTAssertFalse(usage!.hasSessionLimit)
        XCTAssertEqual(usage!.weeklyUtilization, 99.5, accuracy: 0.01)
    }

    // MARK: Threshold alerts

    // Fixed reset dates: a window's reset time is one timestamp across polls
    private let sessionWindow = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let weeklyWindow = Date(timeIntervalSinceReferenceDate: 800_500_000)

    private func usage(session: Double, weekly: Double = 10, sessionResetsAt: Date? = nil) -> UsageData {
        UsageData(sessionUtilization: session, sessionResetsAt: sessionResetsAt ?? sessionWindow,
                  weeklyUtilization: weekly, weeklyResetsAt: weeklyWindow,
                  sonnetUtilization: nil, sonnetResetsAt: nil, modelLimits: [],
                  extraUsageEnabled: false, extraUsageMonthlyLimit: nil, extraUsageUsedCredits: nil)
    }

    @MainActor
    func testAlertsFireOncePerThresholdPerWindow() {
        let alerts = UsageAlerts(testing: true)
        var sent: [String] = []
        alerts.testSink = { sent.append($0.title) }

        alerts.evaluate(account: "a@x.com", usage: usage(session: 50))
        XCTAssertTrue(sent.isEmpty)

        alerts.evaluate(account: "a@x.com", usage: usage(session: 83))
        XCTAssertEqual(sent, ["Session limit at 83%"])

        alerts.evaluate(account: "a@x.com", usage: usage(session: 85))   // same window: silent
        XCTAssertEqual(sent.count, 1)

        alerts.evaluate(account: "a@x.com", usage: usage(session: 96))   // crosses 95
        XCTAssertEqual(sent.last, "Session limit at 96%")
        XCTAssertEqual(sent.count, 2)
    }

    @MainActor
    func testResetNoticeOnlyAfterRunningHot() {
        let alerts = UsageAlerts(testing: true)
        var sent: [String] = []
        alerts.testSink = { sent.append($0.title) }

        let nextWindow = sessionWindow.addingTimeInterval(5 * 3600)

        // Ran hot, then a new window began at a low value
        alerts.evaluate(account: "a@x.com", usage: usage(session: 90))
        alerts.evaluate(account: "a@x.com", usage: usage(session: 2, sessionResetsAt: nextWindow))
        XCTAssertTrue(sent.contains("Session limit reset"), "sent: \(sent)")

        // A quiet account's window rolling over says nothing
        sent = []
        alerts.evaluate(account: "b@x.com", usage: usage(session: 20))
        alerts.evaluate(account: "b@x.com", usage: usage(session: 1, sessionResetsAt: nextWindow))
        XCTAssertTrue(sent.isEmpty, "sent: \(sent)")
    }

    @MainActor
    func testAlertsPerAccountAndPerModelLimit() {
        let alerts = UsageAlerts(testing: true)
        var sent: [(title: String, body: String)] = []
        alerts.testSink = { sent.append($0) }

        var withModel = usage(session: 10)
        withModel = UsageData(sessionUtilization: 10, sessionResetsAt: withModel.sessionResetsAt,
                              weeklyUtilization: 10, weeklyResetsAt: withModel.weeklyResetsAt,
                              sonnetUtilization: nil, sonnetResetsAt: nil,
                              modelLimits: [ModelLimit(name: "Fable", utilization: 97, resetsAt: nil)],
                              extraUsageEnabled: false, extraUsageMonthlyLimit: nil, extraUsageUsedCredits: nil)
        alerts.evaluate(account: "a@x.com", usage: withModel)
        XCTAssertTrue(sent.allSatisfy { $0.title == "Fable limit at 97%" }, "sent: \(sent)")
        XCTAssertEqual(sent.count, 2)   // crossed both 80 and 95
        XCTAssertTrue(sent[0].body.contains("a@x.com"))
    }

    // MARK: Claude Desktop credential parsing

    @MainActor
    func testDesktopCacheDecryptRoundTripAndTokenCollection() throws {
        // Encrypt a realistic nested cache the way Electron safeStorage does
        let cache = #"{"outer":{"expiresAt":2000,"accessToken":"sk-ant-oat-NEW"},"legacy":"{\"expire_ts\":1000,\"t\":\"sk-ant-oat-OLD\"}","noise":"not-a-token"}"#
        let key = Data((0..<16).map { UInt8($0) })
        var encrypted = Data("v10".utf8)
        encrypted.append(try aesEncrypt(Data(cache.utf8), key: key))

        let plain = ClaudeDesktopCredentials.decrypt(encrypted, key: key)
        XCTAssertNotNil(plain)
        let decoded = try JSONSerialization.jsonObject(with: plain!)

        var found: [(token: String, expires: Double)] = []
        ClaudeDesktopCredentials.collectTokens(decoded, expires: 0, into: &found)
        let ordered = found.sorted { $0.expires > $1.expires }.map(\.token)
        XCTAssertEqual(ordered, ["sk-ant-oat-NEW", "sk-ant-oat-OLD"])
    }

    @MainActor
    func testDesktopDecryptRejectsWrongMagicAndShortBlobs() {
        let key = Data(repeating: 7, count: 16)
        XCTAssertNil(ClaudeDesktopCredentials.decrypt(Data("v11junk".utf8), key: key))
        XCTAssertNil(ClaudeDesktopCredentials.decrypt(Data("v1".utf8), key: key))
        // (A wrong key isn't asserted: PKCS7 unpadding of garbage can succeed
        // by chance; the JSON parse upstream rejects it either way.)
    }

    private func aesEncrypt(_ plain: Data, key: Data) throws -> Data {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: plain.count + kCCBlockSizeAES128)
        var outLength = 0
        let capacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            plain.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                inPtr.baseAddress, plain.count,
                                outPtr.baseAddress, capacity, &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw KeychainError.invalidData }
        return out.prefix(outLength)
    }
}
