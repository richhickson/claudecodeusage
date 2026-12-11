import SwiftUI
import WidgetKit

// Desktop widget showing the menu bar app's latest reading (issue backlog
// item 7; layout adapted from the telno fork, with thanks). The app writes a
// snapshot to the shared app group on every poll; the widget only reads it.

private let appGroupIdentifier = "DFL38M27U3.com.helpfully.ClaudeUsage"
private let usageSnapshotKey = "latestUsageSnapshot"

struct WidgetSnapshot: Codable {
    let account: String
    let sessionPercentage: Int?     // nil: account has no 5-hour limit
    let weeklyPercentage: Int
    let modelName: String?
    let modelPercentage: Int?
    let lastUpdated: Date

    static let placeholder = WidgetSnapshot(
        account: "you@example.com",
        sessionPercentage: 42,
        weeklyPercentage: 18,
        modelName: "Fable",
        modelPercentage: 31,
        lastUpdated: Date()
    )
}

struct ClaudeUsageEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct ClaudeUsageProvider: TimelineProvider {
    func placeholder(in context: Context) -> ClaudeUsageEntry {
        ClaudeUsageEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (ClaudeUsageEntry) -> Void) {
        completion(ClaudeUsageEntry(date: Date(), snapshot: loadSnapshot() ?? .placeholder))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ClaudeUsageEntry>) -> Void) {
        let entry = ClaudeUsageEntry(date: Date(), snapshot: loadSnapshot())
        let nextUpdate = Date().addingTimeInterval(15 * 60)
        completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
    }

    private func loadSnapshot() -> WidgetSnapshot? {
        guard let defaults = UserDefaults(suiteName: appGroupIdentifier),
              let data = defaults.data(forKey: usageSnapshotKey) else {
            return nil
        }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }
}

struct ClaudeUsageWidgetEntryView: View {
    let entry: ClaudeUsageEntry

    var body: some View {
        if let snapshot = entry.snapshot {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "chart.bar.fill")
                        .foregroundStyle(statusColor(worst(snapshot)))
                    Text("Claude Usage")
                        .font(.headline)
                        .lineLimit(1)
                }

                VStack(spacing: 7) {
                    if let session = snapshot.sessionPercentage {
                        usageRow(title: "Session", percentage: session)
                    }
                    usageRow(title: "Weekly", percentage: snapshot.weeklyPercentage)
                    if let name = snapshot.modelName, let model = snapshot.modelPercentage {
                        usageRow(title: name, percentage: model)
                    }
                }

                Spacer(minLength: 0)

                Text("Updated \(entry.snapshot!.lastUpdated.formatted(.relative(presentation: .named)))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: "chart.bar.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("Claude Usage")
                    .font(.headline)
                Text("Open the menu bar app once to load usage data.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
    }

    private func worst(_ snapshot: WidgetSnapshot) -> Int {
        max(snapshot.sessionPercentage ?? 0, snapshot.weeklyPercentage, snapshot.modelPercentage ?? 0)
    }

    private func usageRow(title: String, percentage: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("\(percentage)%")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(statusColor(percentage))
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.quaternary)
                    Capsule()
                        .fill(statusColor(percentage))
                        .frame(width: geometry.size.width * CGFloat(min(max(percentage, 0), 100)) / 100)
                }
            }
            .frame(height: 5)
        }
    }

    private func statusColor(_ percentage: Int) -> Color {
        if percentage >= 90 { return .red }
        if percentage >= 70 { return .orange }
        return .green
    }
}

struct ClaudeUsageWidget: Widget {
    let kind = "ClaudeUsageWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ClaudeUsageProvider()) { entry in
            ClaudeUsageWidgetEntryView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Claude Usage")
        .description("Your latest Claude usage, from the menu bar app.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
