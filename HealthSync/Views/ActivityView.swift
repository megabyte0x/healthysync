import SwiftUI

struct ActivityView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var navigator: AppNavigator

    var body: some View {
        NavigationStack {
            HealthPage {
                HealthHeadline(title: "Activity")
                    .padding(.top, 12)
                Picker("List", selection: $navigator.activityMode) {
                    Text("What was sent").tag(AppNavigator.ActivityMode.sent)
                    Text("iOS wake-ups").tag(AppNavigator.ActivityMode.wakeUps)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
            } content: {
                switch navigator.activityMode {
                case .sent: SentActivity()
                case .wakeUps: WakeUpActivity()
                }
            }
            .refreshable { await appState.refresh() }
            .toolbar(.hidden, for: .navigationBar)
            .navigationTitle("Activity")
        }
    }
}

// MARK: - What was sent

private struct SentActivity: View {
    @EnvironmentObject private var appState: AppState
    @State private var logs: [SyncLogEntry] = []
    @State private var hasLoaded = false

    var body: some View {
        // Until the longer list is read, the entries that Home already holds are shown.
        let entries = hasLoaded ? logs : appState.logs
        let countMax = hasLoaded ? AppState.activityLogsCountMax : AppState.recentLogsCountMax
        let isComplete = entries.count < countMax
        let now = Date()
        let feed = ActivityFeed(
            logs: entries, runs: appState.syncDiagnostics, isComplete: isComplete
        )

        VStack(alignment: .leading, spacing: 0) {
            if feed.items.isEmpty {
                ActivityEmptyState(
                    title: "Nothing sent yet",
                    detail: "Syncs and connection checks appear here "
                        + "once HealthSync starts sending."
                )
            } else {
                ActivityDayCard(day: ActivityDay(
                    logs: entries, items: feed.items, isComplete: isComplete, now: now
                ))
                ForEach(ActivitySection.sections(of: feed.items, now: now)) { section in
                    HealthSection(title: section.title) { ActivityList(items: section.items) }
                }
            }
        }
        // The newest entry changes with every sync, and the longer list then follows.
        .task(id: appState.logs.first?.id) {
            logs = await appState.activityLogs()
            hasLoaded = true
        }
    }
}

private struct ActivityDayCard: View {
    let day: ActivityDay

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(day.title)
                .font(.healthSection)
                .fixedSize(horizontal: false, vertical: true)
            GeometryReader { geometry in
                track(width: geometry.size.width)
            }
            .frame(height: 24)
            HStack {
                Text("Midnight")
                Spacer()
                Text("Now")
            }
            .font(.footnote)
        }
        .foregroundStyle(HealthField.sent.ink)
        .padding(16)
        .background(HealthField.sent.background)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(day.spokenSummary)
    }

    private func track(width: CGFloat) -> some View {
        let markSize: CGFloat = 16
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(HealthField.sent.line)
                .frame(height: 8)
            ForEach(day.marks) { mark in
                RoundedRectangle(cornerRadius: mark.isFailure ? 4 : markSize / 2)
                    .fill(HealthField.sent.background)
                    .strokeBorder(
                        mark.isFailure ? HealthPalette.bad : HealthField.sent.line, lineWidth: 4
                    )
                    .frame(width: markSize, height: markSize)
                    .offset(x: mark.position * (width - markSize))
            }
        }
        .frame(maxHeight: .infinity)
    }
}

private struct ActivityEmptyState: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.healthSection)
            Text(detail)
                .font(.callout)
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(HealthField.unset.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 26)
        .background(HealthField.unset.background)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .accessibilityElement(children: .combine)
    }
}

/// A list of activity lines on a thin line of their own.
struct ActivityList: View {
    let items: [ActivityItem]
    /// Names the day of a line from before today, where no day title stands above the list.
    var namesDay = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                ActivityLine(
                    level: item.level, title: item.title, detail: item.detail,
                    time: namesDay
                        ? ActivityTime.text(for: item.date)
                        : item.date.formatted(.dateTime.hour().minute()),
                    isLast: item.id == items.last?.id
                )
            }
        }
    }
}

private struct ActivityLine: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    let level: SyncLogLevel
    let title: String
    let detail: String?
    let time: String
    let isLast: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            titleLayout {
                titleText
                    .frame(maxWidth: .infinity, alignment: .leading)
                timeText
            }
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(HealthPalette.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 32)
        .padding(.bottom, isLast ? 0 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topLeading) { mark }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            [level.spokenName, title, time, detail ?? ""]
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
        )
    }

    /// The time stands beside the title, and under it at the accessibility sizes.
    private var titleLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
    }

    private var titleText: some View {
        Text(title)
            .font(.callout.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var timeText: some View {
        Text(time)
            .font(.footnote)
            .foregroundStyle(HealthPalette.dim)
            // A date under the title takes a second line rather than run off the side.
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
    }

    private var mark: some View {
        VStack(spacing: 4) {
            Image(systemName: level.icon)
                .font(.callout)
                .healthColumnIcon()
                .foregroundStyle(level.color)
            if !isLast {
                Capsule()
                    .fill(HealthPalette.hairline)
                    .frame(width: 4)
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(width: 22)
    }
}

extension SyncLogLevel {
    /// Each level has its own shape, so the list reads without color.
    var icon: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.square.fill"
        }
    }

    var color: Color {
        switch self {
        case .success: HealthPalette.switchOn
        case .info: HealthPalette.dim
        case .warning: HealthPalette.caution
        case .error: HealthPalette.bad
        }
    }

    var spokenName: String {
        switch self {
        case .success: "Done"
        case .info: "Note"
        case .warning: "Warning"
        case .error: "Problem"
        }
    }
}

// MARK: - iOS wake-ups

private struct WakeUpActivity: View {
    /// The list shows only the newest runs; older ones stay in the store.
    private static let runCountMax = 20

    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HealthSection {
                HealthNotice(kind: .plain, message: noticeText)
                    .accessibilityIdentifier("sync-diagnostics-notice")
            }
            HealthSection(title: "Latest") { summary }
            if runs.isEmpty {
                ActivityEmptyState(
                    title: "No wake-ups recorded",
                    detail: "iOS hasn’t started a background sync yet."
                )
            } else {
                HealthSection(title: "Recent") { history }
            }
        }
    }

    private var runs: [SyncDiagnosticEntry] {
        Array(appState.syncDiagnostics.prefix(Self.runCountMax))
    }

    private var noticeText: String {
        let text = "A scheduled check is a request to iOS and not a promise. "
            + "This keeps times and results only, never health values."
        guard appState.isDiagnosticsFixture else { return text }
        return "Synthetic data for \(appState.settings.backendURL). " + text
    }

    private var summary: some View {
        HealthRowGroup {
            summaryRow(
                "Last wake-up", detail: appState.lastBackgroundWake?.wakeSummary,
                date: appState.lastBackgroundWake?.occurredAt,
                identifier: "sync-diagnostics-last-background-wake"
            )
            HealthRowDivider()
            summaryRow(
                "Last upload tried", date: appState.status.lastAttemptedSyncAt,
                identifier: "sync-diagnostics-last-upload-attempt"
            )
            HealthRowDivider()
            summaryRow(
                "Last upload that worked", date: appState.status.lastSuccessfulSyncAt,
                identifier: "sync-diagnostics-last-upload-success"
            )
            HealthRowDivider()
            summaryRow(
                "Next check requested", detail: nextCheckDetail,
                date: appState.scheduledBackgroundRefreshAt,
                missing: "None", identifier: "sync-diagnostics-next-refresh"
            )
        }
    }

    private var nextCheckDetail: String? {
        if let error = appState.backgroundScheduleError { return error }
        return appState.scheduledBackgroundRefreshAt == nil ? nil : "No earlier than this"
    }

    private func summaryRow(
        _ title: String, detail: String? = nil, date: Date?, missing: String = "Never",
        identifier: String
    ) -> some View {
        HealthRow(
            title: title, detail: detail, value: date.map(ActivityTime.text(for:)) ?? missing,
            accessory: nil
        )
        .accessibilityIdentifier(identifier)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(runs.enumerated()), id: \.element.id) { index, run in
                ActivityLine(
                    level: run.wakeLevel, title: run.wakeTitle, detail: run.wakeDetail,
                    time: ActivityTime.text(for: run.occurredAt), isLast: index == runs.count - 1
                )
                .accessibilityIdentifier("sync-diagnostics-history-\(index)")
            }
        }
    }
}

extension SyncDiagnosticEntry {
    /// The wake-up in a few words, for example "New Apple Health data, completed".
    var wakeSummary: String { "\(wakeTitle), \(outcome.label.lowercased())" }
}

enum ActivityTime {
    /// The time alone for today, and the day with it otherwise.
    static func text(for date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(.dateTime.hour().minute())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
