import AppIntents
import SwiftUI
import WidgetKit

struct OverviewWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    let entry: QuotaOverviewEntry

    var body: some View {
        Group {
            if let snapshot = entry.snapshot, !snapshot.availableToolCards.isEmpty {
                switch family {
                case .systemSmall:
                    OverviewSmallWidgetContent(snapshot: snapshot, now: entry.date)
                case .systemMedium:
                    OverviewMediumWidgetContent(snapshot: snapshot, now: entry.date) {
                        refreshButton
                    }
                case .systemLarge:
                    OverviewLargeWidgetContent(snapshot: snapshot, now: entry.date) {
                        refreshButton
                    }
                default:
                    OverviewMediumWidgetContent(snapshot: snapshot, now: entry.date) {
                        refreshButton
                    }
                }
            } else {
                emptyState
            }
        }
        .widgetURL(OpenPulseDeepLink.url(for: nil))
        .containerBackground(for: .widget) {
            WidgetSurfaceStyle.canvasGradient(for: colorScheme)
        }
    }

    private var refreshButton: some View {
        Button(intent: RefreshQuotaWidgetIntent()) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(
                    Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("等待 Mac 同步")
                .font(.system(size: 13, weight: .bold))
            Text("打开 Mac 端 OpenPulse\n即可自动同步全部工具配额")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
