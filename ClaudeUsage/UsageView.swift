import SwiftUI
import AppKit
import Charts
import ServiceManagement

/// Usage history window: daily peaks over 7/30/90/365 days, per account
/// (issue #16 follow-up). Has its own account picker so any account can be
/// inspected without changing the menu bar selection.
struct HistoryView: View {
    @ObservedObject var manager: UsageManager
    @State private var rangeDays = 30
    @State private var service: String?

    private var activeService: String? { service ?? manager.selectedProfileService }
    private var rollups: [DailyUsageRollup] {
        guard let account = manager.account(of: activeService) else { return [] }
        return UsageHistoryStore.shared.dailyRollups(account: account, days: rangeDays)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if manager.profiles.count > 1 {
                    Picker("Account", selection: Binding(
                        get: { activeService ?? "" },
                        set: { service = $0 }
                    )) {
                        ForEach(manager.profiles) { profile in
                            Text(profile.label).tag(profile.service)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 240)
                } else {
                    Text(manager.profiles.first?.label ?? "Usage History")
                        .font(.headline)
                }
                Spacer()
                Picker("Range", selection: $rangeDays) {
                    Text("7d").tag(7)
                    Text("30d").tag(30)
                    Text("90d").tag(90)
                    Text("1y").tag(365)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }

            if rollups.count < 2 {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("History builds up while the app runs.\nCheck back in a few days.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                // An account with no 5-hour limit records only zeros for
                // session: a flat zero line is noise, not data (issue #17)
                let showSession = rollups.contains { $0.peakSession > 0 }
                Chart(rollups, id: \.day) { rollup in
                    LineMark(x: .value("Day", rollup.day, unit: .day),
                             y: .value("Peak %", rollup.peakWeekly),
                             series: .value("Metric", "Weekly peak"))
                        .foregroundStyle(by: .value("Metric", "Weekly peak"))
                        .interpolationMethod(.monotone)
                    if showSession {
                        LineMark(x: .value("Day", rollup.day, unit: .day),
                                 y: .value("Peak %", rollup.peakSession),
                                 series: .value("Metric", "Session peak"))
                            .foregroundStyle(by: .value("Metric", "Session peak"))
                            .interpolationMethod(.monotone)
                    }
                    if let model = rollup.peakModel {
                        LineMark(x: .value("Day", rollup.day, unit: .day),
                                 y: .value("Peak %", model),
                                 series: .value("Metric", "Model peak"))
                            .foregroundStyle(by: .value("Metric", "Model peak"))
                            .interpolationMethod(.monotone)
                    }
                }
                .chartForegroundStyleScale([
                    "Weekly peak": Color.blue,
                    "Session peak": Color.green.opacity(0.7),
                    "Model peak": Color.orange.opacity(0.8),
                ])
                .chartYScale(domain: 0...100)
                .chartLegend(position: .top, alignment: .leading)

                statsRow()
            }
        }
        .padding()
        .frame(minWidth: 540, minHeight: 360)
    }

    @ViewBuilder
    private func statsRow() -> some View {
        let peak = rollups.map(\.peakWeekly).max() ?? 0
        let average = rollups.map(\.peakWeekly).reduce(0, +) / Double(max(rollups.count, 1))
        let hotDays = rollups.filter { $0.peakWeekly >= 90 }.count
        HStack(spacing: 16) {
            Label(String(format: "Weekly peak %.0f%%", peak), systemImage: "arrow.up.to.line")
            Label(String(format: "Avg daily peak %.0f%%", average), systemImage: "chart.bar")
            Label("\(hotDays) day\(hotDays == 1 ? "" : "s") at 90%+", systemImage: "flame")
                .foregroundColor(hotDays > 0 ? .orange : .secondary)
        }
        .font(.caption)
        .foregroundColor(.secondary)
    }
}

struct UsageView: View {
    @ObservedObject var manager: UsageManager
    @ObservedObject var sessionMonitor: SessionMonitor
    @ObservedObject var statusMonitor: StatusMonitor
    @ObservedObject var updateInstaller: UpdateInstaller
    @ObservedObject private var cliUpdate = CliUpdateCheck.shared
    @Environment(\.openURL) var openURL
    @State private var launchAtLogin: Bool = {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }()
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: "chart.bar.fill")
                    .foregroundColor(.accentColor)
                Text("Claude Usage")
                    .font(.headline)
                Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()

                if manager.isLoading {
                    ProgressView()
                        .scaleEffect(0.7)
                }
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            
            // Update available banner
            if let newVersion = manager.updateAvailable {
                updateBanner(newVersion)
            }

            Divider()

            // Live Claude Code sessions (when alert hooks are installed)
            if sessionMonitor.hooksInstalled && !sessionMonitor.sessions.isEmpty {
                sessionsSection()
                Divider()
            }

            // Account selector (only when several Claude Code logins exist)
            if manager.profiles.count > 1 {
                profilePicker()
            }

            if let error = manager.error {
                errorView(error)
            } else if let usage = manager.usage {
                usageContent(usage)
            } else {
                loadingView()
            }
            
            Divider()

            // Claude service status (from status.claude.com)
            statusRow()

            // Newer Claude Code CLI available (checked daily against npm)
            if let cliVersion = cliUpdate.latestVersion {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Claude Code \(cliVersion) available")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Copy update command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("npm install -g @anthropic-ai/claude-code", forType: .string)
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }

            Divider()

            // Footer
            footerView()
        }
        .frame(width: 280)
    }
    
    @ViewBuilder
    func profilePicker() -> some View {
        Picker("Account", selection: Binding(
            get: { manager.selectedProfileService ?? "" },
            set: { manager.selectProfile($0) }
        )) {
            ForEach(manager.profiles) { profile in
                Text(profile.label).tag(profile.service)
            }
        }
        .pickerStyle(.menu)
        .frame(maxWidth: .infinity)
        .labelsHidden()
        .accessibilityLabel("Claude account")
        .help("Choose a Claude account")
        .padding(.horizontal)
        .padding(.top, 10)
    }

    @ViewBuilder
    func usageContent(_ usage: UsageData) -> some View {
        VStack(spacing: 16) {
            // Session usage — hidden for accounts without a 5-hour limit
            // (Ultra verified accounts, issue #17)
            if usage.hasSessionLimit {
                UsageRow(
                    title: "Session",
                    subtitle: "5-hour window",
                    percentage: usage.sessionPercentage,
                    resetsAt: usage.sessionResetsAt,
                    color: colorForPercentage(usage.sessionPercentage),
                    sparkline: manager.sessionHistory,
                    sparklineLabel: "24h"
                )
            }

            // Weekly usage
            UsageRow(
                title: "Weekly",
                subtitle: "7-day window",
                percentage: usage.weeklyPercentage,
                resetsAt: usage.weeklyResetsAt,
                color: colorForPercentage(usage.weeklyPercentage),
                sparkline: manager.weeklyHistory,
                sparklineLabel: "7d",
                footnote: manager.weeklyForecast ?? manager.weeklyPeaks
            )
            
            // Model-scoped weekly limits (Fable, Opus, etc.)
            ForEach(usage.modelLimits, id: \.name) { limit in
                UsageRow(
                    title: limit.name,
                    subtitle: "Model weekly limit",
                    percentage: limit.percentage,
                    resetsAt: limit.resetsAt,
                    color: colorForPercentage(limit.percentage)
                )
            }

            // Sonnet only (if available)
            if let sonnetPct = usage.sonnetPercentage {
                UsageRow(
                    title: "Sonnet Only",
                    subtitle: "Model-specific",
                    percentage: sonnetPct,
                    resetsAt: usage.sonnetResetsAt,
                    color: colorForPercentage(sonnetPct)
                )
            }

            // Extra usage / overage (if enabled)
            if usage.extraUsageEnabled, let limit = usage.extraUsageMonthlyLimit, let used = usage.extraUsageUsedCredits {
                OverageRow(
                    usedDollars: used / 100,
                    limitDollars: limit / 100,
                    percentage: usage.extraUsagePercentage ?? 0
                )
            }
        }
        .padding()
    }
    
    @ViewBuilder
    func sessionsSection() -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CLAUDE SESSIONS")
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)

            ForEach(sessionMonitor.sessions) { session in
                Button(action: {
                    AppDelegate.shared?.popover?.performClose(nil)
                    sessionMonitor.focusSession(session)
                }) {
                    HStack(spacing: 8) {
                        Text(sessionIcon(session))
                            .font(.caption)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(session.projectName)
                                .font(.caption)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Text(sessionLabel(session))
                                .font(.caption2)
                                .foregroundColor(session.status == .needsAttention && !session.acknowledged ? .orange : .secondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        Text(session.updatedAt.formatted(.relative(presentation: .named)))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Jump to this session's terminal window")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    func sessionIcon(_ session: ClaudeSession) -> String {
        switch session.status {
        case .needsAttention: return session.acknowledged ? "🔕" : "🔔"
        case .running: return "⚙️"
        case .finished: return "✅"
        }
    }

    func sessionLabel(_ session: ClaudeSession) -> String {
        switch session.status {
        case .needsAttention:
            if session.acknowledged { return "Waiting (seen)" }
            return session.message.isEmpty ? "Needs your input" : session.message
        case .running:
            return "Working…"
        case .finished:
            return "Finished"
        }
    }

    @ViewBuilder
    func errorView(_ error: String) -> some View {
        VStack(spacing: 12) {
            if error.contains("Not logged in") {
                Image(systemName: "person.crop.circle.badge.questionmark")
                    .font(.largeTitle)
                    .foregroundColor(.blue)

                Text("Not Signed In")
                    .font(.headline)

                Text("This app uses your Claude Code login from the macOS Keychain, or Claude Desktop's login when that's enabled in Settings.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Text("Run `claude` in Terminal and log in, or enable \"Include Claude Desktop's login\" in Settings if you use Claude Desktop.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Button("Open Terminal & Run Claude") {
                    launchClaudeCLI()
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)

                Button("Install Claude Code") {
                    openURL(URL(string: "https://docs.anthropic.com/en/docs/claude-code/overview")!)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundColor(.orange)

                Text(error)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity)
    }
    
    @ViewBuilder
    func loadingView() -> some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Loading usage data...")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity)
    }
    
    @ViewBuilder
    func updateBanner(_ newVersion: String) -> some View {
        VStack(spacing: 4) {
            switch updateInstaller.state {
            case .idle:
                if let downloadURL = manager.updateDownloadURL {
                    Button(action: {
                        Task { await updateInstaller.installUpdate(from: downloadURL) }
                    }) {
                        HStack {
                            Image(systemName: "arrow.down.circle.fill")
                            Text("Update to v\(newVersion) & Relaunch")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                } else {
                    // No zip asset found — fall back to manual download
                    Button(action: {
                        openURL(URL(string: "https://github.com/richhickson/claudecodeusage/releases/latest")!)
                    }) {
                        HStack {
                            Image(systemName: "arrow.down.circle.fill")
                            Text("Update Available: v\(newVersion)")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
            case .downloading:
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.6)
                    Text("Downloading v\(newVersion)…").font(.caption)
                }
            case .installing:
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.6)
                    Text("Verifying & installing…").font(.caption)
                }
            case .relaunching:
                Text("Relaunching…").font(.caption)
            case .failed(let message):
                Text("Update failed: \(message)")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Download manually") {
                    openURL(URL(string: "https://github.com/richhickson/claudecodeusage/releases/latest")!)
                }
                .font(.caption)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    func statusRow() -> some View {
        if let indicator = statusMonitor.indicator {
            Button(action: {
                openURL(URL(string: StatusMonitor.statusPageURL)!)
            }) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor(indicator))
                        .frame(width: 8, height: 8)
                    Text(statusMonitor.statusDescription.isEmpty ? "Claude status" : statusMonitor.statusDescription)
                        .font(.caption)
                        .foregroundColor(indicator == "none" ? .secondary : .primary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(statusMonitor.incidentName.isEmpty ? "Open status.claude.com" : statusMonitor.incidentName)
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
    }

    func statusColor(_ indicator: String) -> Color {
        switch indicator {
        case "none": return .green
        case "minor": return .yellow
        case "major": return .orange
        default: return .red // critical
        }
    }

    @ViewBuilder
    func footerView() -> some View {
        VStack(spacing: 8) {
            Button(action: {
                Task { await manager.checkForUpdates() }
            }) {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("Check for Updates")
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .padding(.top, 8)

            Toggle("Launch at Login", isOn: $launchAtLogin)
                .toggleStyle(.checkbox)
                .font(.caption)
                .onChange(of: launchAtLogin) { newValue in
                    do {
                        if newValue {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        launchAtLogin = !newValue
                    }
                }
                .padding(.horizontal)

            Divider()

            HStack {
                if let lastUpdated = manager.lastUpdated {
                    Text("Updated \(lastUpdated.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button(action: {
                    Task { await manager.refresh() }
                }) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(manager.isLoading)

                Button(action: {
                    openURL(URL(string: "https://claude.ai")!)
                }) {
                    Image(systemName: "globe")
                }
                .buttonStyle(.borderless)

                Button(action: {
                    AppDelegate.shared?.openHistoryWindow()
                }) {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .buttonStyle(.borderless)
                .help("Usage history (7/30/90/365 days)")

                Button(action: {
                    AppDelegate.shared?.openSettingsWindow()
                }) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Claude Code settings (CLAUDE.md, retention)")

                Button(action: {
                    NSApplication.shared.terminate(nil)
                }) {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal)

            Divider()

            Button(action: {
                openURL(URL(string: "https://x.com/richhickson")!)
            }) {
                Text("Created by @richhickson")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
            .padding(.bottom, 8)
        }
        .background(Color(NSColor.controlBackgroundColor))
    }
    
    func colorForPercentage(_ pct: Int) -> Color {
        if pct >= 90 { return .red }
        if pct >= 70 { return .orange }
        return .green
    }

    func launchClaudeCLI() {
        let script = """
        tell application "Terminal"
            activate
            do script "claude"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var error: NSDictionary?
            appleScript.executeAndReturnError(&error)
        }
    }
}

/// Tiny utilization-over-time line (0–100 scale), issue #16
struct Sparkline: View {
    let points: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            Path { path in
                for (index, value) in points.enumerated() {
                    let x = geometry.size.width * CGFloat(index) / CGFloat(max(points.count - 1, 1))
                    let y = geometry.size.height * (1 - CGFloat(min(max(value, 0), 100)) / 100)
                    let point = CGPoint(x: x, y: y)
                    index == 0 ? path.move(to: point) : path.addLine(to: point)
                }
            }
            .stroke(color.opacity(0.7), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
        }
    }
}

struct UsageRow: View {
    let title: String
    let subtitle: String
    let percentage: Int
    let resetsAt: Date?
    let color: Color
    var sparkline: [Double] = []
    var sparklineLabel: String = ""
    var footnote: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Text("\(percentage)%")
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundColor(color)
            }

            // Progress bar
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(NSColor.separatorColor))
                        .frame(height: 8)

                    RoundedRectangle(cornerRadius: 4)
                        .fill(color)
                        .frame(width: geometry.size.width * CGFloat(percentage) / 100, height: 8)
                }
            }
            .frame(height: 8)

            // History sparkline (needs ~1h of snapshots before it appears)
            if sparkline.count >= 12 {
                HStack(alignment: .bottom, spacing: 4) {
                    Sparkline(points: sparkline, color: color)
                        .frame(height: 16)
                    if !sparklineLabel.isEmpty {
                        Text(sparklineLabel)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .help("Utilization over the last \(sparklineLabel)")
            }

            // Reset time
            if let resetsAt = resetsAt {
                HStack {
                    Image(systemName: "clock")
                        .font(.caption2)
                    Text("Resets \(formatTimeRemaining(resetsAt))")
                        .font(.caption)
                }
                .foregroundColor(.secondary)
            }

            // Burn-rate forecast / weekly peaks
            if let footnote {
                HStack(spacing: 4) {
                    Image(systemName: "chart.line.uptrend.xyaxis")
                        .font(.caption2)
                    Text(footnote)
                        .font(.caption)
                }
                .foregroundColor(footnote.hasPrefix("On pace") ? .orange : .secondary)
            }
        }
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
    
    func formatTimeRemaining(_ date: Date) -> String {
        let now = Date()
        let diff = date.timeIntervalSince(now)
        
        if diff <= 0 { return "soon" }
        
        let hours = Int(diff / 3600)
        let minutes = Int((diff.truncatingRemainder(dividingBy: 3600)) / 60)
        
        if hours > 24 {
            let days = hours / 24
            let remainingHours = hours % 24
            return "in \(days)d \(remainingHours)h"
        }
        
        return "in \(hours)h \(minutes)m"
    }
}

struct OverageRow: View {
    let usedDollars: Double
    let limitDollars: Double
    let percentage: Int

    var color: Color {
        if percentage >= 90 { return .red }
        if percentage >= 70 { return .orange }
        return .blue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Overage")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text("Extra usage this month")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("$\(String(format: "%.2f", usedDollars))")
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundColor(color)
                    Text("of $\(String(format: "%.0f", limitDollars)) limit")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            // Progress bar
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(NSColor.separatorColor))
                        .frame(height: 8)

                    RoundedRectangle(cornerRadius: 4)
                        .fill(color)
                        .frame(width: geometry.size.width * CGFloat(min(percentage, 100)) / 100, height: 8)
                }
            }
            .frame(height: 8)
        }
        .padding(12)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
}

#Preview {
    UsageView(manager: UsageManager(), sessionMonitor: SessionMonitor(), statusMonitor: StatusMonitor(), updateInstaller: UpdateInstaller())
}
