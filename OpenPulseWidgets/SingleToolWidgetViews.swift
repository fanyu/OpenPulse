import AppIntents
import SwiftUI
import WidgetKit

struct SingleToolWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    let entry: QuotaToolEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                accessoryCircularView
            case .accessoryRectangular:
                accessoryRectangularView
            case .accessoryInline:
                accessoryInlineView
            case .systemSmall:
                SingleToolSmallWidgetContent(
                    tool: entry.tool,
                    card: entry.card,
                    snapshotUpdatedAt: entry.snapshot?.updatedAt,
                    now: entry.date
                )
            case .systemMedium:
                SingleToolMediumWidgetContent(
                    tool: entry.tool,
                    card: entry.card,
                    snapshotUpdatedAt: entry.snapshot?.updatedAt,
                    now: entry.date
                ) {
                    refreshButton
                }
            default:
                SingleToolSmallWidgetContent(
                    tool: entry.tool,
                    card: entry.card,
                    snapshotUpdatedAt: entry.snapshot?.updatedAt,
                    now: entry.date
                )
            }
        }
        .widgetURL(OpenPulseDeepLink.url(for: entry.tool))
        .containerBackground(for: .widget) {
            if isHomeScreenFamily {
                WidgetSurfaceStyle.canvasGradient(
                    for: colorScheme,
                    accent: entry.tool.brandAccentColor(for: colorScheme)
                )
            } else {
                Color.clear
            }
        }
    }

    private var isHomeScreenFamily: Bool {
        family == .systemSmall || family == .systemMedium || family == .systemLarge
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

    // MARK: - Lock Screen Accessories

    private var accessoryCircularView: some View {
        let now = entry.date
        let card = entry.card
        let fraction = card?.effectivePrimaryFraction(at: now) ?? 0
        let pctText = card?.primaryDisplayText(at: now) ?? "—"

        return Gauge(value: fraction, in: 0...1) {
            Text(entry.tool.shortDisplayName.prefix(3).uppercased())
                .font(.system(size: 8.5, weight: .bold))
        } currentValueLabel: {
            Text(pctText.replacingOccurrences(of: "%", with: ""))
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .gaugeStyle(.accessoryCircular)
    }

    private var accessoryRectangularView: some View {
        let now = entry.date
        let card = entry.card
        let fraction = card?.effectivePrimaryFraction(at: now) ?? 0
        let primaryText = card?.primaryDisplayText(at: now) ?? "—"

        return VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                Image(systemName: entry.tool.iconName)
                    .font(.system(size: 10.5, weight: .bold))
                Text(entry.tool.shortDisplayName)
                    .font(.system(size: 12, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if let resetAt = card?.primaryResetAt, resetAt > now {
                    Text(QuotaSnapshotFormatters.compactClock(resetAt))
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                Text("\(card?.primaryWindowLabel ?? "5H") \(primaryText)")
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                if let sec = card?.secondaryDisplayText(at: now),
                   let secLabel = card?.secondaryWindowLabel {
                    Text("\(secLabel) \(sec)")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Gauge(value: fraction, in: 0...1) {
                EmptyView()
            }
            .gaugeStyle(.accessoryLinear)
            .labelsHidden()
        }
    }

    @ViewBuilder
    private var accessoryInlineView: some View {
        let now = entry.date
        let card = entry.card
        let primaryText = card?.primaryDisplayText(at: now) ?? "—"

        if let resetAt = card?.primaryResetAt, resetAt > now {
            Text("\(entry.tool.shortDisplayName) \(primaryText) · \(QuotaSnapshotFormatters.compactClock(resetAt))")
        } else {
            Text("\(entry.tool.shortDisplayName) \(primaryText)")
        }
    }
}
