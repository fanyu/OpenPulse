import AppIntents
import SwiftUI
import WidgetKit

struct MultiAccountWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    let entry: QuotaToolEntry

    var body: some View {
        let accent = entry.tool.brandAccentColor(for: colorScheme)

        Group {
            switch family {
            case .systemSmall:
                MultiAccountFiveHourSmallContent(
                    tool: entry.tool,
                    card: entry.card,
                    snapshotUpdatedAt: entry.snapshot?.updatedAt,
                    now: entry.date,
                    mode: entry.windowMode
                ) {
                    modeToggleButton(accent: accent, compact: true)
                }
            case .systemMedium:
                MultiAccountFiveHourMediumContent(
                    tool: entry.tool,
                    card: entry.card,
                    snapshotUpdatedAt: entry.snapshot?.updatedAt,
                    now: entry.date,
                    mode: entry.windowMode
                ) {
                    modeToggleButton(accent: accent, compact: false)
                } refreshButton: {
                    refreshButton
                }
            case .systemLarge:
                MultiAccountFiveHourLargeContent(
                    tool: entry.tool,
                    card: entry.card,
                    snapshotUpdatedAt: entry.snapshot?.updatedAt,
                    now: entry.date,
                    mode: entry.windowMode
                ) {
                    modeToggleButton(accent: accent, compact: false)
                } refreshButton: {
                    refreshButton
                }
            default:
                MultiAccountFiveHourMediumContent(
                    tool: entry.tool,
                    card: entry.card,
                    snapshotUpdatedAt: entry.snapshot?.updatedAt,
                    now: entry.date,
                    mode: entry.windowMode
                ) {
                    modeToggleButton(accent: accent, compact: false)
                } refreshButton: {
                    refreshButton
                }
            }
        }
        .widgetURL(OpenPulseDeepLink.url(for: entry.tool))
        .containerBackground(for: .widget) {
            WidgetSurfaceStyle.canvasGradient(
                for: colorScheme,
                accent: accent
            )
        }
    }

    private func modeToggleButton(accent: Color, compact: Bool) -> some View {
        Button(intent: ToggleMultiAccountWindowIntent(tool: entry.tool)) {
            MultiAccountModePillLabel(mode: entry.windowMode, accent: accent, compact: compact)
        }
        .buttonStyle(.plain)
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
}
