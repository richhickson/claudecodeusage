import Foundation
import Security
import CommonCrypto
@preconcurrency import UserNotifications
import WidgetKit
import CryptoKit

struct ModelLimit {
    let name: String
    let utilization: Double
    let resetsAt: Date?

    var percentage: Int { Int(utilization) }
}

struct UsageData {
    /// Ultra-plan verified accounts have no 5-hour limit; the API then omits
    /// `five_hour` entirely and the Session card is hidden (issue #17)
    var hasSessionLimit: Bool = true
    let sessionUtilization: Double
    let sessionResetsAt: Date?
    let weeklyUtilization: Double
    let weeklyResetsAt: Date?
    let sonnetUtilization: Double?
    let sonnetResetsAt: Date?
    let modelLimits: [ModelLimit]
    let extraUsageEnabled: Bool
    let extraUsageMonthlyLimit: Double?
    let extraUsageUsedCredits: Double?

    var sessionPercentage: Int { Int(sessionUtilization) }
    var weeklyPercentage: Int { Int(weeklyUtilization) }
    var sonnetPercentage: Int? { sonnetUtilization.map { Int($0) } }
    var extraUsagePercentage: Int? {
        guard extraUsageEnabled, let limit = extraUsageMonthlyLimit, let used = extraUsageUsedCredits, limit > 0 else { return nil }
        return Int((used / limit) * 100)
    }
}

/// One Claude Code login found in the Keychain. Each CLAUDE_CONFIG_DIR keeps
/// its own entry (see ClaudeConfigManager.keychainServices), so a machine can
/// hold several profiles at once.
struct ClaudeProfile: Identifiable {
    let service: String        // Keychain service name
    var label: String          // account email once known, else a fallback
    var email: String?         // account of the item's current login, once known
    var usage: UsageData?
    var error: String?
    var id: String { service }

}

/// A Claude credential store can contain MCP logins without a Claude account.
/// nil means a valid store that should not appear in the account selector.
enum ClaudeCredentialParser {
    static func accessToken(from data: Data) throws -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw KeychainError.invalidCredentialFormat
        }
        guard let account = json["claudeAiOauth"] else { return nil }
        guard let oauth = account as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KeychainError.missingOAuthToken(availableKeys: "claudeAiOauth")
        }
        return token
    }
}

/// Claude Desktop keeps its own login, separate from Claude Code's Keychain
/// entries: an OAuth token cache in its config.json, encrypted with Electron
/// safeStorage ("v10" + AES-128-CBC, key derived from the "Claude Safe
/// Storage" Keychain password). Desktop keeps those tokens fresh while it
/// runs, so for people who mostly use Desktop it is the login that works.
/// Opt-in (off by default): reading it asks Keychain permission once.
/// Adapted from the telno fork, with thanks.
@MainActor
enum ClaudeDesktopCredentials {
    /// Pseudo Keychain service used as the profile id for the Desktop login
    static let profileService = "Claude Desktop"

    static let enabledKey = "desktopCredentialsEnabled"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    static var configURL: URL {
        ClaudeConfigManager.homeDir
            .appendingPathComponent("Library/Application Support/Claude/config.json")
    }

    /// Desktop is installed and has signed in at least once
    static var isPresent: Bool {
        guard let json = readConfig() else { return false }
        return json["oauth:tokenCacheV2"] is String || json["oauth:tokenCache"] is String
    }

    private static func readConfig() -> [String: Any]? {
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Derived safeStorage key, kept for the run so the Keychain is read once
    nonisolated(unsafe) private static var cachedKey: Data?

    /// OAuth access tokens from Desktop's cache, newest-expiring first. Field
    /// names inside the cache aren't documented, so tokens are found by their
    /// `sk-ant-oat` prefix wherever they sit.
    static func accessTokens() throws -> [String] {
        guard let json = readConfig() else { throw KeychainError.notLoggedIn }
        let blobs = ["oauth:tokenCacheV2", "oauth:tokenCache"].compactMap { json[$0] as? String }
        guard !blobs.isEmpty else { throw KeychainError.notLoggedIn }

        let key = try safeStorageKey()
        var found: [(token: String, expires: Double)] = []
        for blob in blobs {
            guard let raw = Data(base64Encoded: blob),
                  let plain = decrypt(raw, key: key),
                  let decoded = try? JSONSerialization.jsonObject(with: plain, options: [.fragmentsAllowed]) else { continue }
            collectTokens(decoded, expires: 0, into: &found)
        }
        var seen = Set<String>()
        let tokens = found.sorted { $0.expires > $1.expires }
            .map(\.token)
            .filter { seen.insert($0).inserted }
        guard !tokens.isEmpty else { throw KeychainError.notLoggedIn }
        return tokens
    }

    /// Walks the decrypted cache; an object's expiry field (if any) is attached
    /// to the tokens found inside it, so the freshest can be tried first.
    static func collectTokens(_ node: Any, expires: Double, into found: inout [(token: String, expires: Double)]) {
        switch node {
        case let dict as [String: Any]:
            var exp = expires
            for (k, v) in dict where k.lowercased().contains("expire") {
                if let n = (v as? NSNumber)?.doubleValue { exp = n }
            }
            for value in dict.values { collectTokens(value, expires: exp, into: &found) }
        case let array as [Any]:
            for value in array { collectTokens(value, expires: expires, into: &found) }
        case let string as String where string.hasPrefix("sk-ant-oat"):
            found.append((string, expires))
        case let string as String where string.hasPrefix("{") || string.hasPrefix("["):
            // Nested JSON-in-a-string
            if let data = string.data(using: .utf8),
               let inner = try? JSONSerialization.jsonObject(with: data) {
                collectTokens(inner, expires: expires, into: &found)
            }
        default:
            break
        }
    }

    /// Reads the "Claude Safe Storage" password with the security CLI. The
    /// first time, macOS asks whether `security` may read it; if the user
    /// declines, Desktop lookup is switched off so the prompt doesn't repeat.
    private static func safeStorageKey() throws -> Data {
        if let cachedKey { return cachedKey }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "Claude Safe Storage", "-w"]
        let pipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errorPipe
        do {
            try process.run()
        } catch {
            throw KeychainError.unexpectedError(status: -1)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let errorString = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              let password = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !password.isEmpty else {
            if errorString.localizedCaseInsensitiveContains("cancel") {
                UserDefaults.standard.set(false, forKey: enabledKey)
                throw KeychainError.accessDenied
            }
            if errorString.contains("could not be found") { throw KeychainError.notLoggedIn }
            throw KeychainError.securityCommandFailed(errorString.isEmpty ? "Exit code \(process.terminationStatus)" : errorString)
        }

        // Chromium/Electron on macOS: PBKDF2-SHA1, salt "saltysalt", 1003 rounds, 16-byte key
        var key = Data(count: kCCKeySizeAES128)
        let saltBytes = Array("saltysalt".utf8)
        let status = key.withUnsafeMutableBytes { keyPtr in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                 password, password.utf8.count,
                                 saltBytes, saltBytes.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                 keyPtr.bindMemory(to: UInt8.self).baseAddress, kCCKeySizeAES128)
        }
        guard status == kCCSuccess else { throw KeychainError.invalidData }
        cachedKey = key
        return key
    }

    /// "v10" + AES-128-CBC (PKCS7) with an IV of 16 spaces
    static func decrypt(_ blob: Data, key: Data) -> Data? {
        guard blob.count > 3, blob.prefix(3) == Data("v10".utf8) else { return nil }
        let cipher = blob.dropFirst(3)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: cipher.count + kCCBlockSizeAES128)
        var outLength = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            cipher.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                inPtr.baseAddress, cipher.count,
                                outPtr.baseAddress, outCapacity, &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(outLength)
    }
}

/// Snapshot of the selected account's usage, written to the shared app group
/// for the desktop widget (fields mirrored in ClaudeUsageWidget.swift)
struct WidgetSnapshot: Codable {
    let account: String
    let sessionPercentage: Int?
    let weeklyPercentage: Int
    let modelName: String?
    let modelPercentage: Int?
    let lastUpdated: Date
}

enum WidgetUsageStore {
    static let appGroupIdentifier = "DFL38M27U3.com.helpfully.ClaudeUsage"
    static let snapshotKey = "latestUsageSnapshot"

    static func save(account: String, usage: UsageData) {
        let topModel = usage.modelLimits.max { $0.utilization < $1.utilization }
        let snapshot = WidgetSnapshot(
            account: account,
            sessionPercentage: usage.hasSessionLimit ? usage.sessionPercentage : nil,
            weeklyPercentage: usage.weeklyPercentage,
            modelName: topModel?.name,
            modelPercentage: topModel.map(\.percentage),
            lastUpdated: Date()
        )
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: snapshotKey)
        WidgetCenter.shared.reloadAllTimelines()
    }
}

/// Threshold alerts: notify at 80% and 95% of any limit, once per reset
/// window per account, and again when a limit that was running hot resets.
/// On by default; toggle in settings. (Concept also in the telno fork.)
@MainActor
final class UsageAlerts {
    static let shared = UsageAlerts()
    static let enabledKey = "thresholdAlertsEnabled"
    static var isEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: enabledKey) != nil else { return true }
        return defaults.bool(forKey: enabledKey)
    }

    let thresholds: [Double] = [80, 95]
    private static let firedKey = "thresholdAlertsFired"

    /// "account|kind" → marks for the current reset window:
    /// "window" (reset epoch), "peak", "t80"/"t95" (1 when sent)
    private var fired: [String: [String: Double]]
    /// Test seam: notifications collected here instead of being posted
    var testSink: (((title: String, body: String)) -> Void)?

    private init() {
        fired = (UserDefaults.standard.dictionary(forKey: Self.firedKey) as? [String: [String: Double]]) ?? [:]
    }

    init(testing: Bool) { fired = [:] }

    func evaluate(account: String, usage: UsageData) {
        guard Self.isEnabled || testSink != nil else { return }
        if usage.hasSessionLimit {
            check(account: account, kind: "Session", value: usage.sessionUtilization, resetsAt: usage.sessionResetsAt)
        }
        check(account: account, kind: "Weekly", value: usage.weeklyUtilization, resetsAt: usage.weeklyResetsAt)
        for limit in usage.modelLimits {
            check(account: account, kind: limit.name, value: limit.utilization, resetsAt: limit.resetsAt)
        }
    }

    private func check(account: String, kind: String, value: Double, resetsAt: Date?) {
        let key = "\(account)|\(kind)"
        var marks = fired[key] ?? [:]
        let window = resetsAt?.timeIntervalSince1970 ?? 0

        // A new reset window began: tell the user if the limit was running hot
        if let previous = marks["window"], previous != window {
            if (marks["peak"] ?? 0) >= thresholds[0] {
                notify(title: "\(kind) limit reset", body: "\(account) is back to \(Int(value))%.")
            }
            marks = [:]
        }
        marks["window"] = window
        marks["peak"] = max(marks["peak"] ?? 0, value)

        for threshold in thresholds where value >= threshold && marks["t\(Int(threshold))"] == nil {
            marks["t\(Int(threshold))"] = 1
            var body = "\(account) has used \(Int(value))% of its \(kind.lowercased()) limit."
            if let resetsAt {
                body += " Resets \(resetsAt.formatted(.relative(presentation: .named)))."
            }
            notify(title: "\(kind) limit at \(Int(value))%", body: body)
        }

        fired[key] = marks
        if testSink == nil {
            UserDefaults.standard.set(fired, forKey: Self.firedKey)
        }
    }

    private func notify(title: String, body: String) {
        if let testSink {
            testSink((title, body))
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    // Shared by the other nudges below, same testability seam
    func post(title: String, body: String) { notify(title: title, body: body) }
}

/// Daily check of the installed Claude Code CLI against npm's latest.
/// Shows a popover row whenever a newer version exists; notifies at most
/// once a week so frequent CLI releases never get noisy.
@MainActor
final class CliUpdateCheck: ObservableObject {
    static let shared = CliUpdateCheck()
    /// npm's latest version, set only when newer than the installed CLI
    @Published var latestVersion: String?

    private static let lastCheckKey = "cliUpdateLastCheckAt"
    private static let lastNotifyKey = "cliUpdateLastNotifyAt"

    func checkIfDue() async {
        guard let installed = UsageManager.installedCliVersion else { return }
        let defaults = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        guard now - defaults.double(forKey: Self.lastCheckKey) > 22 * 3600 else { return }
        defaults.set(now, forKey: Self.lastCheckKey)

        guard let url = URL(string: "https://registry.npmjs.org/@anthropic-ai/claude-code/latest"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let latest = json["version"] as? String else { return }

        guard Self.isNewer(latest, than: installed) else {
            latestVersion = nil
            return
        }
        latestVersion = latest
        if UsageAlerts.isEnabled, now - defaults.double(forKey: Self.lastNotifyKey) > 7 * 86400 {
            defaults.set(now, forKey: Self.lastNotifyKey)
            UsageAlerts.shared.post(title: "Claude Code \(latest) available",
                                    body: "You have \(installed). Update: npm install -g @anthropic-ai/claude-code")
        }
    }

    /// Numeric dotted-component compare: "2.1.70" newer than "2.1.69"
    nonisolated static func isNewer(_ candidate: String, than installed: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = installed.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

/// One notification at the start of each ISO week summarising the week
/// before, per account, from the daily rollups
@MainActor
final class WeeklyRecap {
    static let shared = WeeklyRecap()
    private static let sentKey = "weeklyRecapSentWeek"
    /// Test seam: lines collected here instead of being posted
    var testSink: ((String) -> Void)?
    private var sentThisRun: String?

    func maybeSend(accounts: [String], store: UsageHistoryStore? = nil, now: Date = Date()) {
        let store = store ?? UsageHistoryStore.shared
        guard UsageAlerts.isEnabled || testSink != nil else { return }
        let week = Self.weekId(now)
        let alreadySent = testSink != nil ? sentThisRun == week
                                          : UserDefaults.standard.string(forKey: Self.sentKey) == week
        guard !alreadySent else { return }

        let lines = accounts.compactMap { account in
            store.weeklyRecap(account: account, now: now).map { recap in
                accounts.count > 1 ? "\(account): \(recap)" : recap
            }
        }
        guard !lines.isEmpty else { return }   // no full past week yet; try again next poll

        sentThisRun = week
        let body = lines.joined(separator: "\n")
        if let testSink {
            testSink(body)
            return
        }
        UserDefaults.standard.set(week, forKey: Self.sentKey)
        UsageAlerts.shared.post(title: "Your Claude week in review", body: body)
    }

    /// "2026-W53" (ISO week, so Monday starts the week everywhere)
    nonisolated static func weekId(_ date: Date) -> String {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone.current
        let c = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return String(format: "%04d-W%02d", c.yearForWeekOfYear ?? 0, c.weekOfYear ?? 0)
    }
}

/// Account emails resolved for Keychain items. A login can change in place:
/// `/login` as another account in that config dir, or a tool that moves
/// logins between items. So an email holds only for the token it was
/// resolved with, and a new token is resolved again.
struct AccountNames {
    private var resolved: [String: (token: SHA256.Digest, email: String)] = [:]

    /// The email resolved for this item's current token, or nil to resolve it
    func email(service: String, token: String) -> String? {
        guard let entry = resolved[service], entry.token == Self.digest(token) else { return nil }
        return entry.email
    }

    /// The last email resolved for this item, to show while its login cannot be read
    func lastEmail(service: String) -> String? {
        resolved[service]?.email
    }

    mutating func remember(service: String, token: String, email: String) {
        resolved[service] = (Self.digest(token), email)
    }

    /// Only a digest is kept, never the token
    private static func digest(_ token: String) -> SHA256.Digest {
        SHA256.hash(data: Data(token.utf8))
    }
}

/// One usage reading, recorded on every successful poll (every 5 minutes)
struct UsageSnapshot: Codable {
    let ts: Date
    let session: Double
    let weekly: Double
    let model: Double?   // highest model-scoped limit at the time
}

/// One day's peaks, kept long after the raw snapshots are pruned.
/// Feeds the History window's 7/30/90/365-day charts.
struct DailyUsageRollup: Codable {
    let day: Date        // start of day
    var peakSession: Double
    var peakWeekly: Double
    var peakModel: Double?
}

struct ProfileUsageHistory: Codable {
    var snapshots: [UsageSnapshot] = []
    var rollups: [DailyUsageRollup] = []
}

/// Local usage history, 30 days per account (its email), in Application
/// Support. Powers the sparklines, burn-rate forecast and weekly-peaks
/// summary (issue #16). Everything stays on this machine.
@MainActor
final class UsageHistoryStore {
    static let shared = UsageHistoryStore()
    static let retentionDays = 30.0        // raw 5-minute snapshots
    static let rollupRetentionDays = 400.0 // daily peaks, for the 1y view

    private var data: [String: ProfileUsageHistory] = [:]
    private let fileURL: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClaudeUsage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("usage-history.json")
        if let raw = try? Data(contentsOf: fileURL) {
            data = Self.decodeHistory(from: raw)
        }
    }

    /// Test seam: in-memory store, never touches the real history file
    init(seed: [String: [UsageSnapshot]]) {
        data = seed.mapValues { snapshots in
            var history = ProfileUsageHistory(snapshots: snapshots)
            history.rollups = Self.rollups(from: snapshots)
            return history
        }
        fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("claudeusage-test-history.json")
    }

    /// Current format, migrating v1.17's plain snapshot-array format in place
    nonisolated static func decodeHistory(from raw: Data) -> [String: ProfileUsageHistory] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let current = try? decoder.decode([String: ProfileUsageHistory].self, from: raw) {
            return current
        }
        if let legacy = try? decoder.decode([String: [UsageSnapshot]].self, from: raw) {
            return legacy.mapValues { snapshots in
                var history = ProfileUsageHistory(snapshots: snapshots)
                history.rollups = Self.rollups(from: snapshots)
                return history
            }
        }
        return [:]
    }

    nonisolated private static func rollups(from snapshots: [UsageSnapshot]) -> [DailyUsageRollup] {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: snapshots) { calendar.startOfDay(for: $0.ts) }
        return byDay.map { day, snaps in
            DailyUsageRollup(day: day,
                             peakSession: snaps.map(\.session).max() ?? 0,
                             peakWeekly: snaps.map(\.weekly).max() ?? 0,
                             peakModel: snaps.compactMap(\.model).max())
        }.sorted { $0.day < $1.day }
    }

    func record(account: String, usage: UsageData) {
        var history = data[account] ?? ProfileUsageHistory()
        let model = usage.modelLimits.map(\.utilization).max()
        history.snapshots.append(UsageSnapshot(ts: Date(),
                                               session: usage.sessionUtilization,
                                               weekly: usage.weeklyUtilization,
                                               model: model))
        history.snapshots.removeAll { $0.ts < Date().addingTimeInterval(-Self.retentionDays * 86_400) }

        // Fold this reading into today's rollup, which outlives the snapshots
        Self.fold(DailyUsageRollup(day: Calendar.current.startOfDay(for: Date()),
                                   peakSession: usage.sessionUtilization,
                                   peakWeekly: usage.weeklyUtilization,
                                   peakModel: model),
                  into: &history.rollups)
        history.rollups.removeAll { $0.day < Date().addingTimeInterval(-Self.rollupRetentionDays * 86_400) }
        data[account] = history
        save()
    }

    /// History was once kept per Keychain item, so an item whose login changed
    /// account mixed both. The first time an item's account is known, its old
    /// history moves to that account, merged with any already there.
    func adoptItemHistory(service: String, account: String) {
        guard let old = data.removeValue(forKey: service) else { return }
        var history = data[account] ?? ProfileUsageHistory()
        history.snapshots = (history.snapshots + old.snapshots).sorted { $0.ts < $1.ts }
        for rollup in old.rollups {
            Self.fold(rollup, into: &history.rollups)
        }
        data[account] = history
        save()
    }

    /// Keep the higher peaks of a day already there, else add the day in order
    private static func fold(_ rollup: DailyUsageRollup, into rollups: inout [DailyUsageRollup]) {
        if let index = rollups.firstIndex(where: { $0.day == rollup.day }) {
            rollups[index].peakSession = max(rollups[index].peakSession, rollup.peakSession)
            rollups[index].peakWeekly = max(rollups[index].peakWeekly, rollup.peakWeekly)
            rollups[index].peakModel = [rollups[index].peakModel, rollup.peakModel].compactMap { $0 }.max()
        } else {
            rollups.append(rollup)
            rollups.sort { $0.day < $1.day }
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let out = try? encoder.encode(data) {
            try? out.write(to: fileURL, options: .atomic)
        }
    }

    /// Daily peaks for the History window, oldest first
    func dailyRollups(account: String, days: Int) -> [DailyUsageRollup] {
        let cutoff = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-Double(days) * 86_400)
        return (data[account]?.rollups ?? []).filter { $0.day >= cutoff }
    }

    /// Values for a sparkline covering the last `hours`, downsampled for drawing
    func series(account: String, hours: Double, keyPath: KeyPath<UsageSnapshot, Double>, maxPoints: Int = 160) -> [Double] {
        let cutoff = Date().addingTimeInterval(-hours * 3600)
        let values = (data[account]?.snapshots ?? []).filter { $0.ts > cutoff }.map { $0[keyPath: keyPath] }
        guard values.count > maxPoints else { return values }
        let step = Double(values.count) / Double(maxPoints)
        return (0..<maxPoints).map { values[Int(Double($0) * step)] }
    }

    /// "On pace to hit 100% Thu 19:00" — only when the recent burn rate
    /// actually crosses 100% before the weekly reset
    func weeklyForecast(account: String, current: UsageData) -> String? {
        guard let resetsAt = current.weeklyResetsAt else { return nil }
        let recent = (data[account]?.snapshots ?? []).filter { $0.ts > Date().addingTimeInterval(-86_400) }

        // Use only the run since the last reset (a drop of >5 points means reset)
        var run: [UsageSnapshot] = []
        for snapshot in recent {
            if let last = run.last, snapshot.weekly < last.weekly - 5 { run = [] }
            run.append(snapshot)
        }
        guard let first = run.first, let last = run.last else { return nil }
        let elapsed = last.ts.timeIntervalSince(first.ts)
        guard elapsed >= 3 * 3600 else { return nil }   // need 3h+ of signal

        let ratePerSecond = (last.weekly - first.weekly) / elapsed
        guard ratePerSecond > 0 else { return nil }
        let projected = last.weekly + ratePerSecond * resetsAt.timeIntervalSince(last.ts)
        guard projected >= 100 else { return nil }

        let hitDate = last.ts.addingTimeInterval((100 - last.weekly) / ratePerSecond)
        let when = hitDate.formatted(Date.FormatStyle().weekday(.abbreviated).hour(.defaultDigits(amPM: .abbreviated)))
        return "On pace to hit 100% \(when)"
    }

    /// "Past 4 weeks peaked at 62% avg" — the upgrade/downgrade answer.
    /// Appears once at least two full past weeks of history exist.
    func weeklyPeaks(account: String) -> String? {
        let calendar = Calendar.current
        let thisWeek = calendar.dateInterval(of: .weekOfYear, for: Date())?.start
        let byWeek = Dictionary(grouping: data[account]?.snapshots ?? []) {
            calendar.dateInterval(of: .weekOfYear, for: $0.ts)?.start ?? $0.ts
        }
        let pastPeaks = byWeek.filter { $0.key != thisWeek }
            .mapValues { $0.map(\.weekly).max() ?? 0 }
            .sorted { $0.key > $1.key }
            .prefix(4)
        guard pastPeaks.count >= 2 else { return nil }
        let average = pastPeaks.map(\.value).reduce(0, +) / Double(pastPeaks.count)
        return String(format: "Past %d weeks peaked at %.0f%% avg", pastPeaks.count, average)
    }

    /// "Weekly peaked at 64%, session at 82% last week." from the daily
    /// rollups of the last full ISO week; nil until that week has data
    func weeklyRecap(account: String, now: Date = Date()) -> String? {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone.current
        guard let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now),
              let lastWeekStart = calendar.date(byAdding: .weekOfYear, value: -1, to: thisWeek.start)
        else { return nil }
        let rollups = (data[account]?.rollups ?? []).filter { $0.day >= lastWeekStart && $0.day < thisWeek.start }
        guard !rollups.isEmpty else { return nil }

        let weekly = rollups.map(\.peakWeekly).max() ?? 0
        let session = rollups.map(\.peakSession).max() ?? 0
        var text = "Weekly peaked at \(Int(weekly))%, session at \(Int(session))%"
        if let model = rollups.compactMap(\.peakModel).max(), model > 0 {
            text += ", model at \(Int(model))%"
        }
        return text + " last week."
    }
}

@MainActor
class UsageManager: ObservableObject {
    @Published var usage: UsageData?
    @Published var error: String?
    @Published var isLoading = false
    @Published var lastUpdated: Date?
    @Published var updateAvailable: String?
    @Published var updateDownloadURL: URL?

    /// All Claude Code logins found in the Keychain, active config dir's first.
    /// With a single profile the app behaves exactly as before.
    @Published var profiles: [ClaudeProfile] = []
    @Published private(set) var selectedProfileService: String? =
        UserDefaults.standard.string(forKey: "selectedProfileService")

    /// Account emails resolved this run, per Keychain item and token
    private var accountNames = AccountNames()

    static let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    static let githubRepo = "richhickson/claudecodeusage"
    /// Version of the installed claude CLI, nil when the CLI isn't found
    static let installedCliVersion: String? = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["claude", "--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            if let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) {
                // Output is like "2.1.69 (Claude Code)" - extract version number
                let version = output.split(separator: " ").first.map(String.init) ?? output
                if !version.isEmpty { return version }
            }
        } catch {}
        return nil
    }()

    // For the User-Agent; the API wants a plausible claude-code version
    static let claudeCodeVersion: String = installedCliVersion ?? "2.1.0"

    // Configured URLSession with timeouts
    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    /// Menu-bar colour and percentage both describe the selected account.
    var maxUtilization: Double {
        guard let usage else { return 0 }
        let model = usage.modelLimits.map(\.utilization).max() ?? 0
        return max(usage.sessionUtilization, usage.weeklyUtilization, model)
    }

    var statusEmoji: String {
        guard usage != nil else { return "❓" }
        if maxUtilization >= 90 { return "🔴" }
        if maxUtilization >= 70 { return "🟡" }
        return "🟢"
    }

    /// Folds the Desktop login into the Keychain profiles. An account already
    /// shown with a working reading drops the Desktop duplicate; an account
    /// whose Keychain login failed (eg an expired CLI token) is healed with
    /// Desktop's reading, so the row works as long as either login does;
    /// an account no Keychain item covers is appended as its own profile.
    nonisolated static func foldDesktopProfile(_ desktop: ClaudeProfile, into profiles: [ClaudeProfile]) -> (profiles: [ClaudeProfile], usedDesktopReading: Bool) {
        var out = profiles
        if let email = desktop.email, let idx = out.firstIndex(where: { $0.email == email }) {
            guard out[idx].usage == nil, let fetched = desktop.usage else { return (out, false) }
            out[idx].usage = fetched
            out[idx].error = nil
            return (out, true)
        }
        var appended = desktop
        if let email = desktop.email { appended.label = "\(email) (Desktop)" }
        out.append(appended)
        return (out, appended.usage != nil)
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }

        let preferred = ClaudeConfigManager.keychainServices
        let services = await Task.detached { Self.discoverKeychainServices(preferred: preferred) }.value

        var newProfiles: [ClaudeProfile] = []
        var recorded = Set<String>()   // one reading per account, however many items hold it
        for service in services {
            var profile = ClaudeProfile(service: service, label: Self.fallbackLabel(service))
            do {
                guard let token = try await getClaudeCodeTokenWithRetry(service: service) else {
                    // MCP-only stores remain untouched in Keychain.
                    continue
                }
                profile.email = accountNames.email(service: service, token: token)
                profile.usage = try await fetchUsageWithRetry(token: token)
                if profile.email == nil, let email = await fetchProfileEmail(token: token) {
                    accountNames.remember(service: service, token: token, email: email)
                    profile.email = email
                }
            } catch let keychainError as KeychainError {
                // eg a locked keychain: nothing shows the login changed, so its last name stands
                profile.label = accountNames.lastEmail(service: service) ?? profile.label
                profile.error = keychainError.localizedDescription
            } catch {
                profile.error = error.localizedDescription
            }
            if let email = profile.email {
                profile.label = email
                UsageHistoryStore.shared.adoptItemHistory(service: service, account: email)
                if let fetched = profile.usage, recorded.insert(email).inserted {
                    UsageHistoryStore.shared.record(account: email, usage: fetched)
                    UsageAlerts.shared.evaluate(account: email, usage: fetched)
                }
            }
            newProfiles.append(profile)
        }

        // Claude Desktop's own login (opt-in): shown only when it belongs to
        // an account no Keychain item already covers
        if ClaudeDesktopCredentials.isEnabled, ClaudeDesktopCredentials.isPresent {
            let service = ClaudeDesktopCredentials.profileService
            var profile = ClaudeProfile(service: service, label: "Claude Desktop")
            do {
                // The cache holds several tokens; try the freshest few
                for token in try ClaudeDesktopCredentials.accessTokens().prefix(3) {
                    guard let fetched = try? await fetchUsageWithRetry(token: token, retriesRemaining: 1) else { continue }
                    profile.usage = fetched
                    profile.email = accountNames.email(service: service, token: token)
                    if profile.email == nil, let email = await fetchProfileEmail(token: token) {
                        accountNames.remember(service: service, token: token, email: email)
                        profile.email = email
                    }
                    break
                }
                if profile.usage == nil {
                    profile.error = "Claude Desktop login didn't work. Open Claude Desktop to refresh it."
                }
            } catch let keychainError as KeychainError {
                profile.error = keychainError.localizedDescription
            } catch {
                profile.error = error.localizedDescription
            }
            let fold = Self.foldDesktopProfile(profile, into: newProfiles)
            newProfiles = fold.profiles
            if fold.usedDesktopReading, let email = profile.email, let fetched = profile.usage {
                UsageHistoryStore.shared.adoptItemHistory(service: service, account: email)
                if recorded.insert(email).inserted {
                    UsageHistoryStore.shared.record(account: email, usage: fetched)
                    UsageAlerts.shared.evaluate(account: email, usage: fetched)
                }
            }
        }

        profiles = newProfiles
        if selectedProfileService == nil || !newProfiles.contains(where: { $0.service == selectedProfileService }) {
            selectedProfileService = newProfiles.first?.service
        }

        WeeklyRecap.shared.maybeSend(accounts: newProfiles.compactMap(\.email))
        await CliUpdateCheck.shared.checkIfDue()
        applySelection()
        lastUpdated = Date()
    }

    // MARK: History (issue #16) — all for the selected profile's account

    /// The account an item's login belongs to, once known: its history is kept under it
    func account(of service: String?) -> String? {
        profiles.first { $0.service == service }?.email
    }

    /// Session sparkline: last 24 hours
    var sessionHistory: [Double] {
        guard let account = account(of: selectedProfileService) else { return [] }
        return UsageHistoryStore.shared.series(account: account, hours: 24, keyPath: \.session)
    }

    /// Weekly sparkline: last 7 days
    var weeklyHistory: [Double] {
        guard let account = account(of: selectedProfileService) else { return [] }
        return UsageHistoryStore.shared.series(account: account, hours: 7 * 24, keyPath: \.weekly)
    }

    var weeklyForecast: String? {
        guard let account = account(of: selectedProfileService), let usage else { return nil }
        return UsageHistoryStore.shared.weeklyForecast(account: account, current: usage)
    }

    var weeklyPeaks: String? {
        guard let account = account(of: selectedProfileService) else { return nil }
        return UsageHistoryStore.shared.weeklyPeaks(account: account)
    }

    /// Switch the popover and menu bar to another profile (no refetch needed)
    func selectProfile(_ service: String) {
        guard profiles.contains(where: { $0.service == service }) else { return }
        selectedProfileService = service
        UserDefaults.standard.set(service, forKey: "selectedProfileService")
        applySelection()
    }

    private func applySelection() {
        let selected = profiles.first { $0.service == selectedProfileService }
        usage = selected?.usage
        error = selected?.error ?? (profiles.isEmpty ? KeychainError.notLoggedIn.localizedDescription : nil)
        if let selected, let usage = selected.usage {
            WidgetUsageStore.save(account: selected.label, usage: usage)
        }
    }

    /// A successful MCP-only read ends retries without creating an error profile.
    private func getClaudeCodeTokenWithRetry(service: String) async throws -> String? {
        for attempt in 0...5 {
            do {
                return try getClaudeCodeToken(service: service)
            } catch let error as KeychainError where error.isRetryable && attempt < 5 {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        throw KeychainError.notLoggedIn
    }

    /// Usage fetch with retry on 429/5xx (exponential backoff) and network errors
    private func fetchUsageWithRetry(token: String, retriesRemaining: Int = 5, backoffSeconds: UInt64 = 2) async throws -> UsageData {
        do {
            return try await fetchUsage(token: token)
        } catch let usageError as UsageError where retriesRemaining > 0 && usageError.isRetryable {
            try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
            return try await fetchUsageWithRetry(token: token, retriesRemaining: retriesRemaining - 1, backoffSeconds: backoffSeconds * 2)
        } catch let urlError as URLError where retriesRemaining > 0 && urlError.isRetryable {
            try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds for network
            return try await fetchUsageWithRetry(token: token, retriesRemaining: retriesRemaining - 1, backoffSeconds: backoffSeconds)
        }
    }

    /// Scan the Keychain for every Claude Code login. `dump-keychain` lists item
    /// attributes only (never secrets), so it triggers no ACL prompt.
    nonisolated private static func discoverKeychainServices(preferred: [String]) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c",
            "/usr/bin/security dump-keychain 2>/dev/null | /usr/bin/grep -o '\"svce\"<blob>=\"Claude Code[^\"]*\"'"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        var found = Set<String>()
        do {
            try process.run()
            // Read before waitUntilExit so a large dump can't deadlock the pipe
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if let out = String(data: data, encoding: .utf8) {
                for line in out.split(separator: "\n") {
                    guard let eq = line.range(of: "=\"") else { continue }
                    let name = String(line[eq.upperBound...].dropLast())
                    // "Claude Code-credentials" or "Claude Code-credentials-<8hex>".
                    // Newer Claude Code splits large blobs into continuation
                    // items ("…-credentials-overflow-a"): raw chunks, not logins.
                    if Self.isCredentialService(name) { found.insert(name) }
                }
            }
        } catch {}

        // Active config dir's entry first, then the rest alphabetically
        var ordered: [String] = []
        for service in preferred where found.contains(service) {
            ordered.append(service)
            found.remove(service)
        }
        ordered.append(contentsOf: found.sorted())
        // Scan found nothing (dump unavailable?) — static list keeps the old path
        return ordered.isEmpty ? preferred : ordered
    }

    /// True for Keychain services that hold a login: the default entry or a
    /// config dir's hex-suffixed one, never an "-overflow-…" continuation chunk
    nonisolated static func isCredentialService(_ name: String) -> Bool {
        name.contains("-credentials") && !name.contains("-overflow")
    }

    private static func fallbackLabel(_ service: String) -> String {
        if service == "Claude Code-credentials" { return "Default" }
        let suffix = service.replacingOccurrences(of: "Claude Code-credentials-", with: "")
        return "Profile \(suffix.prefix(8))"
    }

    /// Account email for a profile tab label, from /api/oauth/profile
    private func fetchProfileEmail(token: String) async -> String? {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/profile")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("claude-code/\(Self.claudeCodeVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        guard let (data, response) = try? await urlSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = json["account"] as? [String: Any] else { return nil }
        return account["email"] as? String
    }

    /// Read only this service: a failed named login must never use another
    /// profile's token through the legacy global fallback.
    private func getClaudeCodeToken(service: String) throws -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw KeychainError.unexpectedError(status: -1)
        }
        // Drain before waiting so a large credential store cannot fill the pipe.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            if process.terminationStatus == 44 { throw KeychainError.notLoggedIn }
            throw KeychainError.securityCommandFailed("security exited with status \(process.terminationStatus)")
        }
        return try ClaudeCredentialParser.accessToken(from: data)
    }

    private func fetchUsage(token: String) async throws -> UsageData {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("claude-code/\(Self.claudeCodeVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        let (data, response) = try await urlSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw UsageError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            // At 100% utilization the API answers 429, but its rate-limit
            // headers still carry utilization and reset times — show those
            // instead of an error at the exact moment they matter most.
            // (Insight from the owenjohnson/claudemonitor fork, with thanks.)
            if httpResponse.statusCode == 429,
               let fromHeaders = Self.usageFromRateLimitHeaders(httpResponse) {
                return fromHeaders
            }
            throw UsageError.apiError(statusCode: httpResponse.statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.invalidResponse
        }

        return Self.parseUsage(json)
    }

    /// UsageData from `anthropic-ratelimit-unified-*` response headers
    /// (0–1 fractions and epoch reset times), or nil when they are absent
    nonisolated static func usageFromRateLimitHeaders(_ response: HTTPURLResponse) -> UsageData? {
        func percent(_ name: String) -> Double? {
            response.value(forHTTPHeaderField: name).flatMap(Double.init).map { $0 * 100 }
        }
        func epoch(_ name: String) -> Date? {
            response.value(forHTTPHeaderField: name).flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
        }
        let session = percent("anthropic-ratelimit-unified-5h-utilization")
        let weekly = percent("anthropic-ratelimit-unified-7d-utilization")
        guard session != nil || weekly != nil else { return nil }
        return UsageData(
            hasSessionLimit: session != nil,
            sessionUtilization: session ?? 0,
            sessionResetsAt: epoch("anthropic-ratelimit-unified-5h-reset"),
            weeklyUtilization: weekly ?? 0,
            weeklyResetsAt: epoch("anthropic-ratelimit-unified-7d-reset"),
            sonnetUtilization: percent("anthropic-ratelimit-unified-7d_sonnet-utilization"),
            sonnetResetsAt: epoch("anthropic-ratelimit-unified-7d_sonnet-reset"),
            modelLimits: [],
            extraUsageEnabled: false,
            extraUsageMonthlyLimit: nil,
            extraUsageUsedCredits: nil
        )
    }

    /// Parse the /api/oauth/usage response. A missing `five_hour` means the
    /// account has no 5-hour limit (Ultra verified accounts, issue #17), not 0%.
    nonisolated static func parseUsage(_ json: [String: Any]) -> UsageData {
        let fiveHour = json["five_hour"] as? [String: Any]
        let sevenDay = json["seven_day"] as? [String: Any]
        // Try new field name first, fall back to legacy
        let sonnet = json["seven_day_sonnet"] as? [String: Any] ?? json["sonnet_only"] as? [String: Any]
        let extraUsage = json["extra_usage"] as? [String: Any]

        // Model-scoped limits (e.g. Fable/Opus weekly caps) come from the `limits` array
        var modelLimits: [ModelLimit] = []
        if let limits = json["limits"] as? [[String: Any]] {
            for limit in limits {
                guard let scope = limit["scope"] as? [String: Any],
                      let model = scope["model"] as? [String: Any],
                      let name = model["display_name"] as? String,
                      let percent = (limit["percent"] as? NSNumber)?.doubleValue else { continue }
                modelLimits.append(ModelLimit(
                    name: name,
                    utilization: percent,
                    resetsAt: parseDate(limit["resets_at"] as? String)
                ))
            }
        }

        return UsageData(
            hasSessionLimit: fiveHour != nil,
            sessionUtilization: fiveHour?["utilization"] as? Double ?? 0,
            sessionResetsAt: parseDate(fiveHour?["resets_at"] as? String),
            weeklyUtilization: sevenDay?["utilization"] as? Double ?? 0,
            weeklyResetsAt: parseDate(sevenDay?["resets_at"] as? String),
            sonnetUtilization: sonnet?["utilization"] as? Double,
            sonnetResetsAt: parseDate(sonnet?["resets_at"] as? String),
            modelLimits: modelLimits,
            extraUsageEnabled: extraUsage?["is_enabled"] as? Bool ?? false,
            extraUsageMonthlyLimit: extraUsage?["monthly_limit"] as? Double,
            extraUsageUsedCredits: extraUsage?["used_credits"] as? Double
        )
    }

    nonisolated private static func parseDate(_ string: String?) -> Date? {
        guard let string = string else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    func checkForUpdates() async {
        guard let url = URL(string: "https://api.github.com/repos/\(Self.githubRepo)/releases/latest") else { return }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github.v3+json", forHTTPHeaderField: "Accept")
        request.setValue("ClaudeUsage/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await urlSession.data(for: request)
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tagName = json["tag_name"] as? String {
                let latestVersion = tagName.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
                if isNewerVersion(latestVersion, than: Self.currentVersion) {
                    updateAvailable = latestVersion
                    // Zip asset URL for in-app update
                    if let assets = json["assets"] as? [[String: Any]],
                       let zip = assets.first(where: { ($0["name"] as? String) == "ClaudeUsage.zip" }),
                       let urlString = zip["browser_download_url"] as? String {
                        updateDownloadURL = URL(string: urlString)
                    }
                }
            }
        } catch {
            // Silently fail - update check is not critical
        }
    }

    private func isNewerVersion(_ latest: String, than current: String) -> Bool {
        let latestParts = latest.split(separator: ".").compactMap { Int($0) }
        let currentParts = current.split(separator: ".").compactMap { Int($0) }

        for i in 0..<max(latestParts.count, currentParts.count) {
            let l = i < latestParts.count ? latestParts[i] : 0
            let c = i < currentParts.count ? currentParts[i] : 0
            if l > c { return true }
            if l < c { return false }
        }
        return false
    }
}

enum KeychainError: LocalizedError {
    case notLoggedIn
    case accessDenied
    case interactionNotAllowed
    case invalidData
    case invalidCredentialFormat
    case unexpectedError(status: OSStatus)
    case securityCommandFailed(String)
    case missingOAuthToken(availableKeys: String)

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Not logged in to Claude Code"
        case .accessDenied:
            return "Keychain access denied. Please allow access in System Settings."
        case .interactionNotAllowed:
            return "Keychain interaction not allowed. Try unlocking your Mac."
        case .invalidData:
            return "Could not read Keychain data"
        case .invalidCredentialFormat:
            return "Invalid credential format in keychain"
        case .unexpectedError(let status):
            return "Keychain error (code: \(status))"
        case .securityCommandFailed(let error):
            return "Keychain access failed: \(error.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .missingOAuthToken(let keys):
            return "No OAuth token in keychain. Found keys: \(keys). Try 'claude' to re-login."
        }
    }

    /// Errors that may resolve after the keychain unlocks (post-sleep/lock/boot)
    var isRetryable: Bool {
        switch self {
        case .notLoggedIn, .invalidCredentialFormat, .invalidData, .interactionNotAllowed, .securityCommandFailed:
            // notLoggedIn is retryable because keychain may not be accessible immediately after boot
            return true
        case .accessDenied, .unexpectedError, .missingOAuthToken:
            return false
        }
    }
}

enum UsageError: LocalizedError {
    case invalidResponse
    case apiError(statusCode: Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid response from API"
        case .apiError(let code):
            if code == 401 {
                return "Authentication expired. Run 'claude' to re-authenticate."
            }
            if code == 429 {
                return "Rate limited by API. Will retry automatically."
            }
            return "API error (code: \(code))"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .apiError(let code):
            return code == 429 || code == 500 || code == 502 || code == 503
        case .invalidResponse:
            return false
        }
    }
}

extension URLError {
    /// Network errors that may resolve after wake from sleep
    var isRetryable: Bool {
        switch self.code {
        case .notConnectedToInternet,
             .networkConnectionLost,
             .dnsLookupFailed,
             .cannotFindHost,
             .cannotConnectToHost,
             .timedOut,
             .secureConnectionFailed:
            return true
        default:
            return false
        }
    }
}
