#if os(iOS)
import SwiftUI

// MARK: - Widget Surface & Palette Primitives

enum WidgetSurfaceStyle {
    static func canvasGradient(for colorScheme: ColorScheme, accent: Color? = nil) -> some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.065, green: 0.078, blue: 0.105), Color(red: 0.095, green: 0.112, blue: 0.150)]
                    : [Color(red: 0.945, green: 0.955, blue: 0.975), Color(red: 0.905, green: 0.922, blue: 0.952)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            if let accent {
                RadialGradient(
                    colors: [
                        accent.opacity(colorScheme == .dark ? 0.24 : 0.14),
                        accent.opacity(colorScheme == .dark ? 0.06 : 0.03),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.12, y: 0.08),
                    startRadius: 2,
                    endRadius: 195
                )
            }
        }
    }

    static func cardFill(for colorScheme: ColorScheme, tint: Color? = nil) -> some ShapeStyle {
        if let tint {
            return AnyShapeStyle(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [
                            tint.opacity(0.14),
                            Color(red: 0.125, green: 0.145, blue: 0.190),
                        ]
                        : [
                            Color.white,
                            tint.opacity(0.065),
                        ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        }
        return AnyShapeStyle(
            colorScheme == .dark
                ? Color(red: 0.125, green: 0.145, blue: 0.190)
                : Color.white
        )
    }

    static func cardStroke(for colorScheme: ColorScheme, tint: Color? = nil) -> Color {
        if let tint {
            return tint.opacity(colorScheme == .dark ? 0.24 : 0.16)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.06)
    }
}

struct WidgetBentoCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 13
    var tint: Color? = nil
    var paddingH: CGFloat = 8
    var paddingV: CGFloat = 7
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, paddingH)
            .padding(.vertical, paddingV)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                WidgetSurfaceStyle.cardFill(for: colorScheme, tint: tint),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(WidgetSurfaceStyle.cardStroke(for: colorScheme, tint: tint), lineWidth: 0.75)
            }
    }
}

// MARK: - Precision Open-Arc Circular Gauge

struct QuotaArcGauge<Center: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let fraction: Double?
    let color: Color
    var lineWidth: CGFloat = 6.5
    var isExhausted: Bool = false
    @ViewBuilder var center: () -> Center

    // 260-degree sweep from bottom-left (140°) clockwise to bottom-right (40°)
    private let trimSpan: CGFloat = 260.0 / 360.0

    private var clampedFraction: Double {
        guard !isExhausted, let fraction, fraction.isFinite else { return 0 }
        return max(0, min(1, fraction))
    }

    var body: some View {
        ZStack {
            Circle()
                .trim(from: 0, to: trimSpan)
                .stroke(
                    Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(140))

            if clampedFraction > 0.001 {
                Circle()
                    .trim(from: 0, to: trimSpan * CGFloat(clampedFraction))
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [color.opacity(0.70), color]),
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(260)
                        ),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(140))
            }

            center()
        }
        .padding(lineWidth / 2)
    }
}

// MARK: - Overview Widget Layouts (Shared by WidgetKit & In-App Gallery)

struct OverviewSmallWidgetContent: View {
    @Environment(\.colorScheme) private var colorScheme
    let snapshot: QuotaSnapshot
    let now: Date

    var body: some View {
        let cards = Array(snapshot.availableToolCards.prefix(4))

        Group {
            if cards.count <= 2 {
                VStack(spacing: 6) {
                    ForEach(cards) { card in
                        stackedCard(card: card)
                    }
                }
            } else {
                // True 2x2 full-height Bento grid filling 100% of the small canvas
                let topRow = Array(cards.prefix(2))
                let bottomRow = Array(cards.dropFirst(2).prefix(2))
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(topRow) { card in
                            quadrantTile(card: card)
                        }
                    }
                    if !bottomRow.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(bottomRow) { card in
                                quadrantTile(card: card)
                            }
                            if bottomRow.count == 1 {
                                syncStampTile
                            }
                        }
                    }
                }
            }
        }
        .padding(8)
    }

    private func quadrantTile(card: ToolQuotaCardSnapshot) -> some View {
        let fraction = card.effectivePrimaryFraction(at: now)
        let status = card.effectiveStatus(at: now, snapshotUpdatedAt: snapshot.updatedAt)
        let isExhausted = status == .exhausted
        let accent = card.tool.brandAccentColor(for: colorScheme)
        let barColor = QuotaPalette.barColor(fraction: fraction, tool: card.tool, isExhausted: isExhausted, colorScheme: colorScheme)
        let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: card.isUnlimited, isExhausted: isExhausted, colorScheme: colorScheme)

        return WidgetBentoCard(cornerRadius: 14, tint: accent, paddingH: 7.5, paddingV: 6.5) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 3) {
                    QuotaToolIcon(tool: card.tool, size: 15)
                    Spacer(minLength: 2)
                    if let sec = card.secondaryDisplayText(at: now) {
                        Text(sec)
                            .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06), in: Capsule())
                    } else {
                        Text(card.primaryWindowLabel == "Premium" ? "月" : card.primaryWindowLabel)
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 2)

                Text(card.primaryDisplayText(at: now))
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor)
                    .minimumScaleFactor(0.72)
                    .lineLimit(1)

                Spacer(minLength: 2)

                VStack(alignment: .leading, spacing: 3) {
                    QuotaProgressBar(fraction: fraction, color: barColor, height: 4, isExhausted: isExhausted)
                    Text(card.tool.shortDisplayName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                }
            }
        }
    }

    private func stackedCard(card: ToolQuotaCardSnapshot) -> some View {
        let fraction = card.effectivePrimaryFraction(at: now)
        let status = card.effectiveStatus(at: now, snapshotUpdatedAt: snapshot.updatedAt)
        let isExhausted = status == .exhausted
        let accent = card.tool.brandAccentColor(for: colorScheme)
        let barColor = QuotaPalette.barColor(fraction: fraction, tool: card.tool, isExhausted: isExhausted, colorScheme: colorScheme)
        let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: card.isUnlimited, isExhausted: isExhausted, colorScheme: colorScheme)

        return WidgetBentoCard(cornerRadius: 14, tint: accent, paddingH: 10, paddingV: 8) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    QuotaToolIcon(tool: card.tool, size: 17)
                    Text(card.tool.shortDisplayName)
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(card.primaryDisplayText(at: now))
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)
                }

                Spacer(minLength: 3)

                QuotaProgressBar(fraction: fraction, color: barColor, height: 5, isExhausted: isExhausted)

                Spacer(minLength: 3)

                HStack(spacing: 4) {
                    if let sec = card.secondaryDisplayText(at: now),
                       let secLabel = card.secondaryWindowLabel {
                        Text("\(secLabel) \(sec)")
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else if let footnote = card.footnote, !footnote.isEmpty {
                        Text(footnote)
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 2)
                    if let resetAt = card.primaryResetAt, resetAt > now {
                        Text(QuotaSnapshotFormatters.compactDate(resetAt, now: now))
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var syncStampTile: some View {
        WidgetBentoCard(cornerRadius: 14, paddingH: 8, paddingV: 7) {
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Text(QuotaSnapshotFormatters.compactClock(snapshot.updatedAt))
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("已同步")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct OverviewMediumWidgetContent<RefreshButton: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let snapshot: QuotaSnapshot
    let now: Date
    var enableLinks: Bool = true
    @ViewBuilder var refreshButton: () -> RefreshButton

    var body: some View {
        let cards = Array(snapshot.availableToolCards.prefix(4))
        let topRow = Array(cards.prefix(2))
        let bottomRow = Array(cards.dropFirst(2).prefix(2))

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.primary)
                Text("OpenPulse")
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(QuotaSnapshotFormatters.relativeSyncText(updatedAt: snapshot.updatedAt, now: now))
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(snapshot.isStale(at: now) ? QuotaPalette.warning(for: colorScheme) : .secondary)
                Spacer(minLength: 4)
                refreshButton()
            }
            .padding(.horizontal, 2)

            VStack(spacing: 6) {
                if !topRow.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(topRow) { card in
                            tileContainer(card: card)
                        }
                    }
                }
                if !bottomRow.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(bottomRow) { card in
                            tileContainer(card: card)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private func tileContainer(card: ToolQuotaCardSnapshot) -> some View {
        if enableLinks {
            Link(destination: OpenPulseDeepLink.url(for: card.tool)) {
                mediumBentoTile(card: card)
            }
        } else {
            mediumBentoTile(card: card)
        }
    }

    private func mediumBentoTile(card: ToolQuotaCardSnapshot) -> some View {
        let fraction = card.effectivePrimaryFraction(at: now)
        let status = card.effectiveStatus(at: now, snapshotUpdatedAt: snapshot.updatedAt)
        let isExhausted = status == .exhausted
        let accent = card.tool.brandAccentColor(for: colorScheme)
        let barColor = QuotaPalette.barColor(fraction: fraction, tool: card.tool, isExhausted: isExhausted, colorScheme: colorScheme)
        let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: card.isUnlimited, isExhausted: isExhausted, colorScheme: colorScheme)

        return WidgetBentoCard(cornerRadius: 13, tint: accent, paddingH: 9, paddingV: 7) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    QuotaToolIcon(tool: card.tool, size: 16)
                    Text(card.tool.shortDisplayName)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(card.primaryDisplayText(at: now))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)
                        .lineLimit(1)
                }

                Spacer(minLength: 3)

                QuotaProgressBar(fraction: fraction, color: barColor, height: 4.5, isExhausted: isExhausted)

                Spacer(minLength: 3)

                HStack(spacing: 4) {
                    if status == .stale {
                        Text("待更新")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(QuotaPalette.warning(for: colorScheme))
                    } else if let sec = card.secondaryDisplayText(at: now),
                              let secLabel = card.secondaryWindowLabel {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(QuotaPalette.barColor(fraction: card.effectiveSecondaryFraction(at: now), tool: card.tool, colorScheme: colorScheme))
                                .frame(width: 4.5, height: 4.5)
                            Text("\(secLabel) \(sec)")
                                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    } else if let footnote = card.footnote, !footnote.isEmpty {
                        Text(footnote)
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text(card.primaryWindowLabel)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 2)

                    if let resetAt = card.primaryResetAt, resetAt > now {
                        Text(QuotaSnapshotFormatters.compactDate(resetAt, now: now))
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }
}

struct OverviewLargeWidgetContent<RefreshButton: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let snapshot: QuotaSnapshot
    let now: Date
    var enableLinks: Bool = true
    @ViewBuilder var refreshButton: () -> RefreshButton

    var body: some View {
        let cards = Array(snapshot.availableToolCards.prefix(4))

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.primary)
                Text("OpenPulse")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                Text(snapshot.sourceDeviceID)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.055), in: Capsule())
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(QuotaSnapshotFormatters.relativeSyncText(updatedAt: snapshot.updatedAt, now: now))
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(snapshot.isStale(at: now) ? QuotaPalette.warning(for: colorScheme) : .secondary)
                refreshButton()
            }
            .padding(.horizontal, 2)

            VStack(spacing: 7) {
                ForEach(cards) { card in
                    if enableLinks {
                        Link(destination: OpenPulseDeepLink.url(for: card.tool)) {
                            largeToolCard(card: card)
                        }
                    } else {
                        largeToolCard(card: card)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
    }

    private func largeToolCard(card: ToolQuotaCardSnapshot) -> some View {
        let accent = card.tool.brandAccentColor(for: colorScheme)

        return WidgetBentoCard(cornerRadius: 15, tint: accent, paddingH: 11, paddingV: 8.5) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    QuotaToolIcon(tool: card.tool, size: 19)
                    Text(card.tool.displayName)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let badge = card.planBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(accent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if card.accounts.count > 1 {
                        Text("\(card.accounts.count) 账号")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    } else if let footnote = card.footnote, !footnote.isEmpty {
                        Text(footnote)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                if card.tool == .antigravity && card.aggregateRows.count >= 2 {
                    HStack(spacing: 10) {
                        ForEach(card.aggregateRows.prefix(2)) { row in
                            largeAntigravityColumn(row: row, tool: card.tool)
                        }
                    }
                } else if let primaryRow = card.aggregateRows.first, primaryRow.windows.count >= 2 {
                    HStack(spacing: 10) {
                        ForEach(primaryRow.windows.prefix(2)) { window in
                            largeWindowColumn(label: window.shortLabel, window: window, tool: card.tool)
                        }
                    }
                } else if let primaryWindow = card.aggregateRows.first?.windows.first {
                    largeWindowColumn(label: primaryWindow.title, window: primaryWindow, tool: card.tool)
                }
            }
        }
    }

    private func largeWindowColumn(label: String, window: QuotaWindowSnapshot, tool: Tool) -> some View {
        let fraction = window.effectiveFraction(at: now)
        let isExhausted = window.isEffectivelyExhausted(at: now)
        let barColor = QuotaPalette.barColor(fraction: fraction, tool: tool, isExhausted: isExhausted, colorScheme: colorScheme)
        let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: window.isUnlimited, isExhausted: isExhausted, colorScheme: colorScheme)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(label)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(window.displayValue(at: now))
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor)
                Spacer(minLength: 2)
                if window.isExpired(at: now) {
                    Text("待更新")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(QuotaPalette.warning(for: colorScheme))
                } else if let resetAt = window.resetAt, resetAt > now {
                    Text(window.id == "5h" ? QuotaSnapshotFormatters.compactClock(resetAt) : QuotaSnapshotFormatters.compactDate(resetAt, now: now))
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            QuotaProgressBar(fraction: fraction, color: barColor, height: 5, isExhausted: isExhausted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func largeAntigravityColumn(row: QuotaMetricRowSnapshot, tool: Tool) -> some View {
        let primary = row.fiveHourWindow ?? row.weeklyWindow
        let fraction = primary?.effectiveFraction(at: now)
        let isExhausted = primary?.isEffectivelyExhausted(at: now) ?? false
        let barColor = QuotaPalette.barColor(fraction: fraction, tool: tool, isExhausted: isExhausted, colorScheme: colorScheme)
        let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: primary?.isUnlimited ?? false, isExhausted: isExhausted, colorScheme: colorScheme)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(row.shortTitle)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(primary?.displayValue(at: now) ?? "—")
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor)
                Spacer(minLength: 2)
                if let weekly = row.weeklyWindow, row.fiveHourWindow != nil {
                    Text("7D \(weekly.displayValue(at: now))")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            QuotaProgressBar(fraction: fraction, color: barColor, height: 5, isExhausted: isExhausted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Single Tool Widget Layouts (Shared by WidgetKit & In-App Gallery)

struct SingleToolSmallWidgetContent: View {
    @Environment(\.colorScheme) private var colorScheme
    let tool: Tool
    let card: ToolQuotaCardSnapshot?
    let snapshotUpdatedAt: Date?
    let now: Date

    var body: some View {
        let accent = tool.brandAccentColor(for: colorScheme)

        VStack(spacing: 0) {
            // Top Identity Row
            HStack(spacing: 5) {
                QuotaToolIcon(tool: tool, size: 19)
                Text(tool.shortDisplayName)
                    .font(.system(size: 12.5, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if let badge = card?.planBadge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(accent.opacity(colorScheme == .dark ? 0.22 : 0.13), in: Capsule())
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 2)

            // Center Precision Arc Gauge
            if let card, card.hasData {
                let fraction = card.effectivePrimaryFraction(at: now)
                let status = card.effectiveStatus(at: now, snapshotUpdatedAt: snapshotUpdatedAt)
                let isExhausted = status == .exhausted
                let ringColor = QuotaPalette.barColor(fraction: fraction, tool: tool, isExhausted: isExhausted, colorScheme: colorScheme)
                let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: card.isUnlimited, isExhausted: isExhausted, colorScheme: colorScheme)

                QuotaArcGauge(
                    fraction: fraction,
                    color: isExhausted ? QuotaPalette.critical(for: colorScheme) : ringColor,
                    lineWidth: 7.5,
                    isExhausted: isExhausted
                ) {
                    VStack(spacing: 0) {
                        if isExhausted, let resetAt = card.primaryResetAt, resetAt > now {
                            Text(resetAt, style: .timer)
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(QuotaPalette.critical(for: colorScheme))
                                .minimumScaleFactor(0.7)
                                .lineLimit(1)
                            Text("冷却中")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(card.primaryDisplayText(at: now))
                                .font(.system(size: 24, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(valueColor)
                                .minimumScaleFactor(0.72)
                                .lineLimit(1)
                            Text(card.primaryWindowLabel)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .frame(width: 82, height: 82)
            } else {
                QuotaArcGauge(fraction: nil, color: accent, lineWidth: 7) {
                    Text("—")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 82, height: 82)
            }

            Spacer(minLength: 2)

            // Bottom Frosted Telemetry Pill
            smallBottomPill(card: card)
        }
        .padding(10)
    }

    private func smallBottomPill(card: ToolQuotaCardSnapshot?) -> some View {
        let status = card?.effectiveStatus(at: now, snapshotUpdatedAt: snapshotUpdatedAt) ?? .unavailable

        return HStack(spacing: 4) {
            if let card, card.hasData {
                if let sec = card.secondaryDisplayText(at: now),
                   let secLabel = card.secondaryWindowLabel {
                    Text("\(secLabel) \(sec)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                } else if let footnote = card.footnote, !footnote.isEmpty {
                    Text(footnote)
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text(card.primaryWindowLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 2)

                if status == .stale {
                    Text("待更新")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(QuotaPalette.warning(for: colorScheme))
                } else if let resetAt = card.primaryResetAt, resetAt > now {
                    HStack(spacing: 2) {
                        Image(systemName: "clock")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(QuotaSnapshotFormatters.compactDate(resetAt, now: now))
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }
            } else {
                Text("等待 Mac 同步")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            WidgetSurfaceStyle.cardFill(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WidgetSurfaceStyle.cardStroke(for: colorScheme), lineWidth: 0.7)
        }
    }
}

struct SingleToolMediumWidgetContent<RefreshButton: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let tool: Tool
    let card: ToolQuotaCardSnapshot?
    let snapshotUpdatedAt: Date?
    let now: Date
    @ViewBuilder var refreshButton: () -> RefreshButton

    var body: some View {
        let accent = tool.brandAccentColor(for: colorScheme)

        HStack(spacing: 8) {
            // Left Hero Gauge Column
            leftHeroPanel(accent: accent)
                .frame(width: 116)

            // Right Detail Telemetry Column
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    if let badge = card?.planBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(colorScheme == .dark ? 0.22 : 0.13), in: Capsule())
                            .lineLimit(1)
                    } else {
                        Text(tool.displayName)
                            .font(.system(size: 11, weight: .bold))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    if let updatedAt = snapshotUpdatedAt {
                        Text(QuotaSnapshotFormatters.relativeSyncText(updatedAt: updatedAt, now: now))
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    refreshButton()
                }
                .padding(.horizontal, 2)

                if let card, card.hasData {
                    rightBreakdown(card: card)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    WidgetBentoCard(cornerRadius: 13, paddingH: 10, paddingV: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Spacer(minLength: 0)
                            Label("等待 Mac 同步", systemImage: "icloud.and.arrow.down")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("打开 Mac 端 OpenPulse 即可自动更新 \(tool.shortDisplayName) 配额")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(10)
    }

    private func leftHeroPanel(accent: Color) -> some View {
        let fraction = card?.effectivePrimaryFraction(at: now)
        let status = card?.effectiveStatus(at: now, snapshotUpdatedAt: snapshotUpdatedAt) ?? .unavailable
        let isExhausted = status == .exhausted
        let ringColor = QuotaPalette.barColor(fraction: fraction, tool: tool, isExhausted: isExhausted, colorScheme: colorScheme)
        let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: card?.isUnlimited ?? false, isExhausted: isExhausted, colorScheme: colorScheme)

        return WidgetBentoCard(cornerRadius: 15, tint: accent, paddingH: 8, paddingV: 8) {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    QuotaToolIcon(tool: tool, size: 16)
                    Text(tool.shortDisplayName)
                        .font(.system(size: 11.5, weight: .bold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }

                Spacer(minLength: 2)

                QuotaArcGauge(
                    fraction: fraction,
                    color: isExhausted ? QuotaPalette.critical(for: colorScheme) : ringColor,
                    lineWidth: 6.5,
                    isExhausted: isExhausted
                ) {
                    VStack(spacing: 0) {
                        if isExhausted, let resetAt = card?.primaryResetAt, resetAt > now {
                            Text(resetAt, style: .timer)
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(QuotaPalette.critical(for: colorScheme))
                                .minimumScaleFactor(0.65)
                                .lineLimit(1)
                            Text("冷却中")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(card?.primaryDisplayText(at: now) ?? "—")
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(valueColor)
                                .minimumScaleFactor(0.7)
                                .lineLimit(1)
                            Text(card?.primaryWindowLabel ?? "5H")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .frame(width: 72, height: 72)

                Spacer(minLength: 2)

                if let resetAt = card?.primaryResetAt, resetAt > now {
                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(QuotaSnapshotFormatters.compactDate(resetAt, now: now))
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                } else {
                    Text(status == .stale ? "待更新" : "实时监控")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(status == .stale ? QuotaPalette.warning(for: colorScheme) : .secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func rightBreakdown(card: ToolQuotaCardSnapshot) -> some View {
        switch card.tool {
        case .codex where card.accounts.count > 1:
            VStack(spacing: 5) {
                ForEach(card.accounts.prefix(3)) { account in
                    accountRowCard(account: account, tool: .codex)
                }
            }

        case .antigravity where card.aggregateRows.count >= 2:
            VStack(spacing: 6) {
                ForEach(card.aggregateRows.prefix(2)) { row in
                    antigravityGroupCard(row: row, tool: .antigravity)
                }
            }

        case .copilot:
            if let window = card.aggregateRows.first?.windows.first {
                VStack(spacing: 6) {
                    windowRowCard(window: window, tool: .copilot, titleOverride: "Premium 配额")
                    HStack(spacing: 6) {
                        WidgetBentoCard(cornerRadius: 11, paddingH: 9, paddingV: 6) {
                            HStack(spacing: 4) {
                                Text("余量")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 2)
                                Text(window.detailText ?? card.footnote ?? "—")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                            }
                            .frame(maxHeight: .infinity)
                        }
                        WidgetBentoCard(cornerRadius: 11, paddingH: 9, paddingV: 6) {
                            HStack(spacing: 4) {
                                Text("Chat")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 2)
                                Text("∞")
                                    .font(.system(size: 13, weight: .bold, design: .rounded))
                                    .foregroundStyle(tool.brandAccentColor(for: colorScheme))
                            }
                            .frame(maxHeight: .infinity)
                        }
                    }
                    .frame(height: 34)
                }
            }

        default:
            if let row = card.aggregateRows.first {
                VStack(spacing: 6) {
                    ForEach(row.windows.prefix(2)) { window in
                        windowRowCard(window: window, tool: card.tool, titleOverride: nil)
                    }
                }
            }
        }
    }

    private func windowRowCard(window: QuotaWindowSnapshot, tool: Tool, titleOverride: String?) -> some View {
        let fraction = window.effectiveFraction(at: now)
        let isExhausted = window.isEffectivelyExhausted(at: now)
        let barColor = QuotaPalette.barColor(fraction: fraction, tool: tool, isExhausted: isExhausted, colorScheme: colorScheme)
        let valueColor = QuotaPalette.valueColor(fraction: fraction, isUnlimited: window.isUnlimited, isExhausted: isExhausted, colorScheme: colorScheme)

        return WidgetBentoCard(cornerRadius: 12, paddingH: 10, paddingV: 7) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(titleOverride ?? window.title)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if window.isExpired(at: now) {
                        Text("待更新")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(QuotaPalette.warning(for: colorScheme))
                    } else if let resetAt = window.resetAt, resetAt > now {
                        Text(window.id == "5h" ? QuotaSnapshotFormatters.compactClock(resetAt) : QuotaSnapshotFormatters.shortResetString(resetAt, now: now))
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    Text(window.displayValue(at: now))
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)
                }

                Spacer(minLength: 4)

                QuotaProgressBar(fraction: fraction, color: barColor, height: 5.5, isExhausted: isExhausted)
            }
        }
    }

    private func antigravityGroupCard(row: QuotaMetricRowSnapshot, tool: Tool) -> some View {
        WidgetBentoCard(cornerRadius: 12, paddingH: 10, paddingV: 6.5) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(row.shortTitle)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let w5 = row.fiveHourWindow {
                        Text("5H \(w5.displayValue(at: now))")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .monospacedDigit()
                    }
                    if let w7 = row.weeklyWindow {
                        Text("7D \(w7.displayValue(at: now))")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 5) {
                    ForEach(row.windows.prefix(2)) { window in
                        let frac = window.effectiveFraction(at: now)
                        let isEx = window.isEffectivelyExhausted(at: now)
                        QuotaProgressBar(
                            fraction: frac,
                            color: QuotaPalette.barColor(fraction: frac, tool: tool, isExhausted: isEx, colorScheme: colorScheme),
                            height: 5,
                            isExhausted: isEx
                        )
                    }
                }
            }
        }
    }

    private func accountRowCard(account: QuotaAccountSnapshot, tool: Tool) -> some View {
        let accent = tool.brandAccentColor(for: colorScheme)
        let row = account.rows.first

        return WidgetBentoCard(cornerRadius: 10, paddingH: 8.5, paddingV: 5.5) {
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    if account.isCurrent {
                        Circle()
                            .fill(accent)
                            .frame(width: 5, height: 5)
                    }
                    Text(account.title)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let w5 = row?.fiveHourWindow {
                        Text("5H \(w5.displayValue(at: now))")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                    }
                    if let w7 = row?.weeklyWindow {
                        Text("7D \(w7.displayValue(at: now))")
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 3)

                if let w5 = row?.fiveHourWindow ?? row?.weeklyWindow {
                    let frac = w5.effectiveFraction(at: now)
                    let isEx = w5.isEffectivelyExhausted(at: now)
                    QuotaProgressBar(
                        fraction: frac,
                        color: QuotaPalette.barColor(fraction: frac, tool: tool, isExhausted: isEx, colorScheme: colorScheme),
                        height: 4,
                        isExhausted: isEx
                    )
                }
                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - Multi-Account 5H / Weekly Widget Model & Layouts (Antigravity Gemini / Codex)

enum MultiAccountWindowMode: String, Codable, CaseIterable, Sendable {
    case fiveHour = "5h"
    case weekly = "7d"

    var shortTitle: String {
        switch self {
        case .fiveHour: "5H"
        case .weekly: "7D"
        }
    }

    var toggled: MultiAccountWindowMode {
        self == .fiveHour ? .weekly : .fiveHour
    }
}

enum MultiAccountWindowModeStore {
    private static func key(for tool: Tool) -> String {
        "widget.multiAccount.windowMode.\(tool.rawValue)"
    }

    static func mode(for tool: Tool, defaults: UserDefaults = .standard) -> MultiAccountWindowMode {
        guard let raw = defaults.string(forKey: key(for: tool)),
              let parsed = MultiAccountWindowMode(rawValue: raw) else {
            return .fiveHour
        }
        return parsed
    }

    @discardableResult
    static func toggle(for tool: Tool, defaults: UserDefaults = .standard) -> MultiAccountWindowMode {
        let next = mode(for: tool, defaults: defaults).toggled
        defaults.set(next.rawValue, forKey: key(for: tool))
        return next
    }
}

struct MultiAccountModePillLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    let mode: MultiAccountWindowMode
    let accent: Color
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 1.5) {
            segment("5H", active: mode == .fiveHour)
            segment("7D", active: mode == .weekly)
        }
        .padding(1.5)
        .background(
            Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.075),
            in: Capsule()
        )
    }

    private func segment(_ title: String, active: Bool) -> some View {
        Text(title)
            .font(.system(size: compact ? 8 : 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(active ? Color.white : Color.secondary)
            .padding(.horizontal, compact ? 4.5 : 5.5)
            .padding(.vertical, compact ? 1.5 : 2)
            .background {
                if active {
                    Capsule().fill(accent)
                }
            }
    }
}

struct QuotaAccountFiveHourItem: Identifiable, Sendable {
    let id: String
    let handle: String
    let planBadge: String?
    let isCurrent: Bool
    let mode: MultiAccountWindowMode
    let fraction: Double?
    let percent: Int?
    let resetAt: Date?
    let isExhausted: Bool
    let isBlockedByWeekly: Bool
    let isExpired: Bool
    let isWeeklyFallbackOnly: Bool

    var isUsable: Bool {
        guard !isBlockedByWeekly, !isExhausted, !isExpired else { return false }
        return (fraction ?? 0) > 0.001
    }

    var primaryDisplayText: String {
        if isBlockedByWeekly { return "周限" }
        if isExpired { return "—" }
        guard let percent else { return "—" }
        return "\(percent)%"
    }

    func footerText(now: Date) -> String {
        if isBlockedByWeekly {
            if let resetAt, resetAt > now {
                return QuotaSnapshotFormatters.compactDate(resetAt, now: now)
            }
            return "周耗尽"
        }
        if isExpired {
            return "待更新"
        }
        if isExhausted {
            if let resetAt, resetAt > now {
                return mode == .weekly
                    ? QuotaSnapshotFormatters.compactDate(resetAt, now: now)
                    : QuotaSnapshotFormatters.compactClock(resetAt)
            }
            return mode == .weekly ? "周耗尽" : "冷却中"
        }
        if isWeeklyFallbackOnly {
            return "7D"
        }
        if let percent, percent >= 100 {
            return "满额"
        }
        if let resetAt, resetAt > now {
            return mode == .weekly
                ? QuotaSnapshotFormatters.compactDate(resetAt, now: now)
                : QuotaSnapshotFormatters.compactClock(resetAt)
        }
        return mode.shortTitle
    }

    static func extract(
        from card: ToolQuotaCardSnapshot?,
        tool: Tool,
        mode: MultiAccountWindowMode = .fiveHour,
        now: Date
    ) -> [QuotaAccountFiveHourItem] {
        guard let card, !card.accounts.isEmpty else { return [] }
        let rawHandles = card.accounts.map { account -> String in
            if let at = account.title.firstIndex(of: "@") {
                let prefix = String(account.title[..<at])
                if !prefix.isEmpty { return prefix }
            }
            return account.title
        }
        let handleCounts = Dictionary(grouping: rawHandles, by: { $0.lowercased() }).mapValues(\.count)

        return zip(card.accounts, rawHandles).map { account, prefix in
            let handle: String = {
                if (handleCounts[prefix.lowercased()] ?? 0) > 1 {
                    return account.title
                }
                return prefix
            }()

            let targetRow: QuotaMetricRowSnapshot? = {
                if tool == .antigravity {
                    return account.rows.first(where: { $0.id.caseInsensitiveCompare("gemini") == .orderedSame })
                        ?? account.rows.first
                }
                return account.rows.first(where: { $0.id == "codex" }) ?? account.rows.first
            }()

            let fiveHour = targetRow?.fiveHourWindow
            let weekly = targetRow?.weeklyWindow

            if mode == .weekly {
                if let weekly {
                    let expired = weekly.isExpired(at: now)
                    let frac = weekly.effectiveFraction(at: now)
                    let pct = weekly.effectivePercent(at: now)
                    let exhausted = weekly.isEffectivelyExhausted(at: now)
                    return QuotaAccountFiveHourItem(
                        id: account.id,
                        handle: handle,
                        planBadge: account.planBadge,
                        isCurrent: account.isCurrent,
                        mode: .weekly,
                        fraction: frac,
                        percent: pct,
                        resetAt: weekly.resetAt,
                        isExhausted: exhausted,
                        isBlockedByWeekly: false,
                        isExpired: expired,
                        isWeeklyFallbackOnly: false
                    )
                }
                return QuotaAccountFiveHourItem(
                    id: account.id,
                    handle: handle,
                    planBadge: account.planBadge,
                    isCurrent: account.isCurrent,
                    mode: .weekly,
                    fraction: nil,
                    percent: nil,
                    resetAt: nil,
                    isExhausted: false,
                    isBlockedByWeekly: false,
                    isExpired: false,
                    isWeeklyFallbackOnly: false
                )
            }

            let isWeeklyExhausted: Bool = {
                if fiveHour?.isBlockedByWeekly == true { return true }
                if let weekly, !weekly.isExpired(at: now), weekly.isEffectivelyExhausted(at: now) {
                    return true
                }
                return false
            }()

            if isWeeklyExhausted {
                return QuotaAccountFiveHourItem(
                    id: account.id,
                    handle: handle,
                    planBadge: account.planBadge,
                    isCurrent: account.isCurrent,
                    mode: .fiveHour,
                    fraction: 0,
                    percent: 0,
                    resetAt: weekly?.resetAt ?? fiveHour?.resetAt,
                    isExhausted: true,
                    isBlockedByWeekly: true,
                    isExpired: false,
                    isWeeklyFallbackOnly: false
                )
            }

            if let fiveHour {
                let expired = fiveHour.isExpired(at: now)
                let frac = fiveHour.effectiveFraction(at: now)
                let pct = fiveHour.effectivePercent(at: now)
                let exhausted = fiveHour.isEffectivelyExhausted(at: now)
                return QuotaAccountFiveHourItem(
                    id: account.id,
                    handle: handle,
                    planBadge: account.planBadge,
                    isCurrent: account.isCurrent,
                    mode: .fiveHour,
                    fraction: frac,
                    percent: pct,
                    resetAt: fiveHour.resetAt,
                    isExhausted: exhausted,
                    isBlockedByWeekly: false,
                    isExpired: expired,
                    isWeeklyFallbackOnly: false
                )
            }

            if let weekly {
                let expired = weekly.isExpired(at: now)
                let frac = weekly.effectiveFraction(at: now)
                let pct = weekly.effectivePercent(at: now)
                let exhausted = weekly.isEffectivelyExhausted(at: now)
                return QuotaAccountFiveHourItem(
                    id: account.id,
                    handle: handle,
                    planBadge: account.planBadge,
                    isCurrent: account.isCurrent,
                    mode: .fiveHour,
                    fraction: frac,
                    percent: pct,
                    resetAt: weekly.resetAt,
                    isExhausted: exhausted,
                    isBlockedByWeekly: false,
                    isExpired: expired,
                    isWeeklyFallbackOnly: true
                )
            }

            return QuotaAccountFiveHourItem(
                id: account.id,
                handle: handle,
                planBadge: account.planBadge,
                isCurrent: account.isCurrent,
                mode: .fiveHour,
                fraction: nil,
                percent: nil,
                resetAt: nil,
                isExhausted: false,
                isBlockedByWeekly: false,
                isExpired: false,
                isWeeklyFallbackOnly: false
            )
        }
    }
}

/// Zero-GeometryReader bottom-up liquid/fuel fill shape for vertical account meter columns.
struct VerticalQuotaFuelFillShape: Shape {
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard fraction > 0.001, rect.width > 0, rect.height > 0 else { return Path() }
        let clamped = max(0, min(1, fraction))
        let fillHeight = max(6, rect.height * CGFloat(clamped))
        let originY = rect.height - fillHeight
        return Path(CGRect(x: 0, y: originY, width: rect.width, height: fillHeight))
    }
}

struct VerticalQuotaMeniscusShape: Shape {
    var fraction: Double
    var lineHeight: CGFloat = 2

    func path(in rect: CGRect) -> Path {
        guard fraction > 0.001, fraction < 0.995, rect.width > 0, rect.height > 0 else { return Path() }
        let clamped = max(0, min(1, fraction))
        let fillHeight = max(6, rect.height * CGFloat(clamped))
        let originY = max(0, rect.height - fillHeight)
        return Path(CGRect(x: 0, y: originY, width: rect.width, height: lineHeight))
    }
}

private func multiAccountBrandTitle(for tool: Tool) -> String {
    tool == .antigravity ? "Gemini" : "Codex"
}

private func multiAccountBarColor(
    item: QuotaAccountFiveHourItem,
    tool: Tool,
    colorScheme: ColorScheme
) -> Color {
    if item.isBlockedByWeekly || item.isExhausted {
        return QuotaPalette.critical(for: colorScheme)
    }
    if item.isExpired {
        return QuotaPalette.warning(for: colorScheme)
    }
    return QuotaPalette.barColor(
        fraction: item.fraction,
        tool: tool,
        isExhausted: false,
        colorScheme: colorScheme
    )
}

private func multiAccountValueColor(
    item: QuotaAccountFiveHourItem,
    colorScheme: ColorScheme
) -> Color {
    if item.isBlockedByWeekly || item.isExhausted {
        return QuotaPalette.critical(for: colorScheme)
    }
    if item.isExpired {
        return QuotaPalette.warning(for: colorScheme)
    }
    return QuotaPalette.valueColor(
        fraction: item.fraction,
        isUnlimited: false,
        isExhausted: false,
        colorScheme: colorScheme
    )
}

// MARK: - Multi-Account Small (2x2 — Fits all 5 accounts in crisp full-width rows)

struct MultiAccountFiveHourSmallContent<ModeToggle: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let tool: Tool
    let card: ToolQuotaCardSnapshot?
    let snapshotUpdatedAt: Date?
    let now: Date
    var mode: MultiAccountWindowMode = .fiveHour
    @ViewBuilder var modeToggle: () -> ModeToggle

    var body: some View {
        let items = QuotaAccountFiveHourItem.extract(from: card, tool: tool, mode: mode, now: now)
        let displayed = Array(items.prefix(5))
        let accent = tool.brandAccentColor(for: colorScheme)

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                QuotaToolIcon(tool: tool, size: 14)
                Text(multiAccountBrandTitle(for: tool))
                    .font(.system(size: 10.5, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 2)
                modeToggle()
            }
            .padding(.horizontal, 1)

            if displayed.isEmpty {
                WidgetBentoCard(cornerRadius: 13, paddingH: 8, paddingV: 8) {
                    VStack(spacing: 4) {
                        Spacer(minLength: 0)
                        Image(systemName: "person.2.slash")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("等待同步账号")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                WidgetBentoCard(cornerRadius: 14, tint: accent, paddingH: 8, paddingV: 6) {
                    VStack(spacing: 0) {
                        ForEach(Array(displayed.enumerated()), id: \.element.id) { index, item in
                            smallAccountRow(item: item)
                                .frame(maxHeight: .infinity)
                            if index < displayed.count - 1 {
                                Rectangle()
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05))
                                    .frame(height: 0.5)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
    }

    private func smallAccountRow(item: QuotaAccountFiveHourItem) -> some View {
        let barColor = multiAccountBarColor(item: item, tool: tool, colorScheme: colorScheme)
        let valueColor = multiAccountValueColor(item: item, colorScheme: colorScheme)

        return VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                Circle()
                    .fill(item.isUsable ? barColor : barColor.opacity(0.65))
                    .frame(width: 4.5, height: 4.5)
                Text(item.handle)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(item.isUsable ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                if item.isExhausted && !item.isBlockedByWeekly, let resetAt = item.resetAt, resetAt > now {
                    Text(mode == .weekly ? QuotaSnapshotFormatters.compactDate(resetAt, now: now) : QuotaSnapshotFormatters.compactClock(resetAt))
                        .font(.system(size: 8.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                Text(item.primaryDisplayText)
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
            }
            QuotaProgressBar(
                fraction: item.isBlockedByWeekly ? 0 : item.fraction,
                color: barColor,
                height: 3.5,
                isExhausted: item.isExhausted || item.isBlockedByWeekly
            )
        }
    }
}

// MARK: - Multi-Account Medium (4x2 — 5-Column Vertical Fuel-Cell Equalizer)

struct MultiAccountFiveHourMediumContent<ModeToggle: View, RefreshButton: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let tool: Tool
    let card: ToolQuotaCardSnapshot?
    let snapshotUpdatedAt: Date?
    let now: Date
    var mode: MultiAccountWindowMode = .fiveHour
    @ViewBuilder var modeToggle: () -> ModeToggle
    @ViewBuilder var refreshButton: () -> RefreshButton

    var body: some View {
        let items = QuotaAccountFiveHourItem.extract(from: card, tool: tool, mode: mode, now: now)
        let usableCount = items.filter(\.isUsable).count

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                QuotaToolIcon(tool: tool, size: 15)
                Text(multiAccountBrandTitle(for: tool))
                    .font(.system(size: 12, weight: .bold))
                    .lineLimit(1)
                modeToggle()
                if !items.isEmpty {
                    Text("可用 \(usableCount)/\(items.count)")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                if let updatedAt = snapshotUpdatedAt {
                    Text(QuotaSnapshotFormatters.relativeSyncText(updatedAt: updatedAt, now: now))
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                refreshButton()
            }
            .padding(.horizontal, 2)

            if items.isEmpty {
                WidgetBentoCard(cornerRadius: 14, paddingH: 12, paddingV: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "icloud.and.arrow.down")
                            .foregroundStyle(.secondary)
                        Text("暂未同步 \(tool.displayName) 多账号配额")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            } else if items.count <= 6 {
                // Signature Vertical Fuel-Cell Equalizer (ideal for 3–6 accounts, especially 5!)
                HStack(spacing: 6) {
                    ForEach(items) { item in
                        verticalFuelColumn(item: item)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // High-density 2-column matrix when > 6 accounts exist (shows up to 8)
                let displayed = Array(items.prefix(8))
                let left = Array(displayed.prefix((displayed.count + 1) / 2))
                let right = Array(displayed.dropFirst(left.count))
                HStack(spacing: 6) {
                    VStack(spacing: 5) {
                        ForEach(left) { compactHorizontalPill(item: $0) }
                    }
                    VStack(spacing: 5) {
                        ForEach(right) { compactHorizontalPill(item: $0) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private func verticalFuelColumn(item: QuotaAccountFiveHourItem) -> some View {
        let fillFraction: Double = (item.isBlockedByWeekly || item.isExhausted || item.isExpired)
            ? 0
            : (item.fraction ?? 0)
        let barColor = multiAccountBarColor(item: item, tool: tool, colorScheme: colorScheme)
        let valueColor = multiAccountValueColor(item: item, colorScheme: colorScheme)
        let cardShape = RoundedRectangle(cornerRadius: 13, style: .continuous)

        return ZStack {
            // Base surface
            cardShape
                .fill(
                    colorScheme == .dark
                        ? Color(red: 0.12, green: 0.14, blue: 0.185)
                        : Color.white
                )

            // Bottom-up translucent liquid fill
            if fillFraction > 0.001 {
                VerticalQuotaFuelFillShape(fraction: fillFraction)
                    .fill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [barColor.opacity(0.38), barColor.opacity(0.16)]
                                : [barColor.opacity(0.26), barColor.opacity(0.10)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .clipShape(cardShape)

                // Crisp top liquid meniscus highlight
                VerticalQuotaMeniscusShape(fraction: fillFraction, lineHeight: 2)
                    .fill(barColor.opacity(colorScheme == .dark ? 0.85 : 0.72))
                    .clipShape(cardShape)
            } else if item.isBlockedByWeekly || item.isExhausted {
                cardShape
                    .fill(QuotaPalette.critical(for: colorScheme).opacity(colorScheme == .dark ? 0.11 : 0.06))
            }

            // Foreground telemetry stack
            VStack(spacing: 0) {
                HStack(spacing: 2.5) {
                    if item.isCurrent {
                        Circle()
                            .fill(barColor)
                            .frame(width: 4.5, height: 4.5)
                    }
                    Text(item.handle)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(item.isUsable ? .primary : .secondary)
                        .minimumScaleFactor(0.65)
                        .lineLimit(1)
                }
                .padding(.top, 7)
                .padding(.horizontal, 4)

                Spacer(minLength: 2)

                Text(item.primaryDisplayText)
                    .font(.system(size: 17.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor)
                    .minimumScaleFactor(0.70)
                    .lineLimit(1)
                    .padding(.horizontal, 3)

                Spacer(minLength: 2)

                Text(item.footerText(now: now))
                    .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(
                        (item.isBlockedByWeekly || item.isExhausted)
                            ? QuotaPalette.critical(for: colorScheme).opacity(0.9)
                            : .secondary
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06),
                        in: Capsule()
                    )
                    .padding(.bottom, 6)
            }
        }
        .overlay {
            cardShape
                .strokeBorder(
                    (item.isBlockedByWeekly || item.isExhausted)
                        ? QuotaPalette.critical(for: colorScheme).opacity(colorScheme == .dark ? 0.28 : 0.20)
                        : (fillFraction > 0.001
                            ? barColor.opacity(colorScheme == .dark ? 0.28 : 0.20)
                            : WidgetSurfaceStyle.cardStroke(for: colorScheme)),
                    lineWidth: 0.75
                )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func compactHorizontalPill(item: QuotaAccountFiveHourItem) -> some View {
        let barColor = multiAccountBarColor(item: item, tool: tool, colorScheme: colorScheme)
        let valueColor = multiAccountValueColor(item: item, colorScheme: colorScheme)

        return WidgetBentoCard(cornerRadius: 9, paddingH: 7, paddingV: 4) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 4) {
                    Text(item.handle)
                        .font(.system(size: 9.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(item.primaryDisplayText)
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)
                }
                QuotaProgressBar(
                    fraction: item.isBlockedByWeekly ? 0 : item.fraction,
                    color: barColor,
                    height: 3.5,
                    isExhausted: item.isExhausted || item.isBlockedByWeekly
                )
            }
        }
    }
}

// MARK: - Multi-Account Large (4x4 — Full-Width Rich Rows for 5–7 Accounts)

struct MultiAccountFiveHourLargeContent<ModeToggle: View, RefreshButton: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let tool: Tool
    let card: ToolQuotaCardSnapshot?
    let snapshotUpdatedAt: Date?
    let now: Date
    var mode: MultiAccountWindowMode = .fiveHour
    @ViewBuilder var modeToggle: () -> ModeToggle
    @ViewBuilder var refreshButton: () -> RefreshButton

    var body: some View {
        let items = QuotaAccountFiveHourItem.extract(from: card, tool: tool, mode: mode, now: now)
        let displayed = Array(items.prefix(7))
        let usableCount = items.filter(\.isUsable).count

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                QuotaToolIcon(tool: tool, size: 17)
                Text(tool.displayName)
                    .font(.system(size: 12.5, weight: .bold))
                    .lineLimit(1)
                modeToggle()
                if !items.isEmpty {
                    Text("可用 \(usableCount)/\(items.count)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                if let updatedAt = snapshotUpdatedAt {
                    Text(QuotaSnapshotFormatters.relativeSyncText(updatedAt: updatedAt, now: now))
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                refreshButton()
            }
            .padding(.horizontal, 2)

            if displayed.isEmpty {
                WidgetBentoCard(cornerRadius: 15, paddingH: 14, paddingV: 14) {
                    VStack(spacing: 6) {
                        Spacer(minLength: 0)
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("等待 Mac 同步 \(tool.displayName) 账号")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 6) {
                    ForEach(displayed) { item in
                        largeAccountRow(item: item)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
    }

    private func largeAccountRow(item: QuotaAccountFiveHourItem) -> some View {
        let barColor = multiAccountBarColor(item: item, tool: tool, colorScheme: colorScheme)
        let valueColor = multiAccountValueColor(item: item, colorScheme: colorScheme)

        let detailLine: String = {
            if item.isBlockedByWeekly {
                if let resetAt = item.resetAt, resetAt > now {
                    return "本周额度耗尽 · \(QuotaSnapshotFormatters.shortResetString(resetAt, now: now)) 重置"
                }
                return "本周额度已耗尽"
            }
            if item.isExpired { return "窗口已到期 · 待同步" }
            if item.isExhausted {
                if let resetAt = item.resetAt, resetAt > now {
                    let timeStr = mode == .weekly
                        ? QuotaSnapshotFormatters.shortResetString(resetAt, now: now)
                        : QuotaSnapshotFormatters.compactClock(resetAt)
                    return mode == .weekly ? "本周已耗尽 · \(timeStr) 恢复" : "5H 冷却中 · \(timeStr) 恢复"
                }
                return mode == .weekly ? "本周额度已耗尽" : "5H 额度已耗尽"
            }
            if let pct = item.percent, pct >= 100 {
                return mode == .weekly ? "7D 满额可用" : "5H 满额可用"
            }
            if let resetAt = item.resetAt, resetAt > now {
                let timeStr = mode == .weekly
                    ? QuotaSnapshotFormatters.shortResetString(resetAt, now: now)
                    : QuotaSnapshotFormatters.compactClock(resetAt)
                return "\(timeStr) 重置"
            }
            return mode == .weekly ? "本周余量" : "5H 余量"
        }()

        return WidgetBentoCard(
            cornerRadius: 13,
            tint: item.isUsable ? barColor : QuotaPalette.critical(for: colorScheme),
            paddingH: 10,
            paddingV: 7
        ) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(barColor)
                        .frame(width: 6, height: 6)
                    Text(item.handle)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(item.isUsable ? .primary : .secondary)
                        .lineLimit(1)
                    if let badge = item.planBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06), in: Capsule())
                    }
                    Spacer(minLength: 4)
                    Text(detailLine)
                        .font(.system(size: 9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(item.isUsable ? .secondary : QuotaPalette.critical(for: colorScheme).opacity(0.85))
                        .lineLimit(1)
                    Text(item.primaryDisplayText)
                        .font(.system(size: 16.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)
                        .frame(minWidth: 38, alignment: .trailing)
                }

                Spacer(minLength: 4)

                QuotaProgressBar(
                    fraction: item.isBlockedByWeekly ? 0 : item.fraction,
                    color: barColor,
                    height: 5.5,
                    isExhausted: item.isExhausted || item.isBlockedByWeekly
                )
            }
        }
    }
}
#endif
