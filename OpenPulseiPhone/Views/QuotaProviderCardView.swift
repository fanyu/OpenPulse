import SwiftUI

struct QuotaProviderCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("ios.antigravityDisplayMode") private var agDisplayMode = "aggregate"

    let card: ToolQuotaCardSnapshot
    let snapshotUpdatedAt: Date
    let now: Date

    var body: some View {
        let accent = card.tool.brandAccentColor(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            header(accent: accent)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)

            Divider()
                .opacity(0.45)

            cardBody
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
        }
        .background {
            ZStack(alignment: .topLeading) {
                shape.fill(Color(.secondarySystemGroupedBackground))
                RadialGradient(
                    colors: [
                        accent.opacity(colorScheme == .dark ? 0.16 : 0.08),
                        accent.opacity(colorScheme == .dark ? 0.03 : 0.015),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.06, y: 0.0),
                    startRadius: 4,
                    endRadius: 220
                )
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        accent.opacity(colorScheme == .dark ? 0.24 : 0.16),
                        Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.75
            )
        }
    }

    // MARK: - Header

    private func header(accent: Color) -> some View {
        HStack(alignment: .center, spacing: 10) {
            QuotaToolIcon(tool: card.tool, size: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(card.tool.displayName)
                        .font(.system(size: 15.5, weight: .semibold))
                        .lineLimit(1)

                    if let badge = card.planBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(accent.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
                            .lineLimit(1)
                    }
                }

                if card.effectiveStatus(at: now, snapshotUpdatedAt: snapshotUpdatedAt) == .stale {
                    Text("等待 Mac 刷新")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(QuotaPalette.warning(for: colorScheme))
                }
            }

            Spacer(minLength: 6)

            if card.tool == .antigravity && card.accounts.count > 1 {
                agModePicker(accent: accent)
            } else {
                Text(card.primaryDisplayText(at: now))
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(
                        QuotaPalette.valueColor(
                            fraction: card.effectivePrimaryFraction(at: now),
                            isUnlimited: card.isUnlimited,
                            isExhausted: card.effectiveStatus(at: now, snapshotUpdatedAt: snapshotUpdatedAt) == .exhausted,
                            colorScheme: colorScheme
                        )
                    )
            }
        }
    }

    private func agModePicker(accent: Color) -> some View {
        HStack(spacing: 2) {
            modeChip(id: "aggregate", label: "聚合", accent: accent)
            modeChip(id: "accounts", label: "账号", accent: accent)
        }
        .padding(2)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06), in: Capsule())
    }

    private func modeChip(id: String, label: String, accent: Color) -> some View {
        let selected = agDisplayMode == id
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                agDisplayMode = id
            }
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(selected ? accent : .secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background {
                    if selected {
                        Capsule()
                            .fill(Color(.tertiarySystemGroupedBackground))
                    }
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Card Body

    @ViewBuilder
    private var cardBody: some View {
        switch card.tool {
        case .antigravity:
            if card.accounts.count > 1 && agDisplayMode == "aggregate" && !card.aggregateRows.isEmpty {
                rowsList(card.aggregateRows, showRowTitle: true)
            } else if !card.accounts.isEmpty {
                accountsList(card.accounts, showAccountHeader: card.accounts.count > 1 || card.accounts.first?.title != card.tool.displayName)
            } else {
                rowsList(card.aggregateRows, showRowTitle: card.aggregateRows.count > 1)
            }

        case .codex:
            if !card.accounts.isEmpty {
                accountsList(card.accounts, showAccountHeader: true)
            } else {
                rowsList(card.aggregateRows, showRowTitle: card.aggregateRows.count > 1)
            }

        case .claudeCode:
            VStack(alignment: .leading, spacing: 12) {
                rowsList(card.aggregateRows, showRowTitle: false)
                if let footnote = card.footnote, !footnote.isEmpty {
                    resetCreditsLine(text: footnote)
                }
            }

        case .copilot:
            rowsList(card.aggregateRows, showRowTitle: false)

        case .workbuddy:
            rowsList(card.aggregateRows, showRowTitle: card.aggregateRows.count > 1)
        }
    }

    // MARK: - Accounts List (Multi-account Codex & Antigravity)

    private func accountsList(_ accounts: [QuotaAccountSnapshot], showAccountHeader: Bool) -> some View {
        let accent = card.tool.brandAccentColor(for: colorScheme)

        return VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                if index > 0 {
                    Divider()
                        .opacity(0.45)
                }

                VStack(alignment: .leading, spacing: 10) {
                    if showAccountHeader {
                        HStack(alignment: .center, spacing: 6) {
                            if accounts.count > 1 && account.isCurrent {
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .fill(accent)
                                    .frame(width: 3, height: 15)
                            }

                            VStack(alignment: .leading, spacing: 1) {
                                Text(account.title)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let subtitle = account.subtitle, !subtitle.isEmpty, subtitle != account.title {
                                    Text(subtitle)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer(minLength: 6)

                            if let badge = account.planBadge, !badge.isEmpty {
                                Text(badge)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(account.isPaid ? accent : .secondary)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2)
                                    .background(
                                        (account.isPaid ? accent : Color.primary).opacity(colorScheme == .dark ? 0.16 : 0.10),
                                        in: Capsule()
                                    )
                            }

                            if accounts.count > 1 && account.isCurrent {
                                Text("当前")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(accent)
                            }
                        }
                    }

                    if !account.rows.isEmpty {
                        let showRowTitles = account.rows.count > 1
                            || card.tool == .antigravity
                            || account.rows.first?.id != "codex"
                        rowsList(account.rows, showRowTitle: showRowTitles)
                    } else if let note = account.statusNote, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("尚未获取配额")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }

                    if let credits = account.resetCreditsSummary, !credits.isEmpty {
                        resetCreditsLine(text: credits)
                    }
                }
            }
        }
    }

    // MARK: - Metric Rows & Window Gauges

    private func rowsList(_ rows: [QuotaMetricRowSnapshot], showRowTitle: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 6) {
                    if showRowTitle {
                        Text(row.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if row.windows.count >= 2 {
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(row.windows) { window in
                                windowGauge(window, showWindowTitle: false)
                            }
                        }
                    } else if let window = row.windows.first {
                        windowGauge(window, showWindowTitle: true)
                    }
                }
            }
        }
    }

    private func windowGauge(_ window: QuotaWindowSnapshot, showWindowTitle: Bool) -> some View {
        let isExpired = window.isExpired(at: now)
        let fraction = window.effectiveFraction(at: now)
        let isExhausted = window.isEffectivelyExhausted(at: now)
        let barColor = QuotaPalette.barColor(
            fraction: fraction,
            tool: card.tool,
            isExhausted: isExhausted,
            colorScheme: colorScheme
        )
        let valueColor = QuotaPalette.valueColor(
            fraction: fraction,
            isUnlimited: window.isUnlimited,
            isExhausted: isExhausted,
            colorScheme: colorScheme
        )

        let resetLabel: String? = {
            guard !window.isUnlimited, let resetAt = window.resetAt else { return nil }
            if isExpired { return nil }
            if window.id == "5h" {
                return QuotaSnapshotFormatters.compactClock(resetAt)
            }
            return QuotaSnapshotFormatters.shortResetString(resetAt, now: now)
        }()

        let footerText: String? = {
            if let detail = window.detailText, !detail.isEmpty {
                return detail
            }
            if window.isBlockedByWeekly && !isExpired {
                return "本周额度已耗尽"
            }
            if !window.isUnlimited, let pct = window.effectivePercent(at: now) {
                return "已用 \(100 - pct)%"
            }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if showWindowTitle {
                    Text(window.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(window.shortLabel)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Text(window.displayValue(at: now))
                    .font(.system(size: 16.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if isExpired {
                    Text("待更新")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(QuotaPalette.warning(for: colorScheme))
                        .lineLimit(1)
                } else if let resetLabel {
                    Text(resetLabel)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            QuotaProgressBar(
                fraction: fraction,
                color: barColor,
                height: 5.5,
                isExhausted: isExhausted
            )

            if let footerText {
                Text(footerText)
                    .font(.system(size: 11, weight: window.isBlockedByWeekly ? .medium : .regular))
                    .monospacedDigit()
                    .foregroundStyle(window.isBlockedByWeekly ? QuotaPalette.warning(for: colorScheme) : .secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resetCreditsLine(text: String) -> some View {
        let accent = card.tool.brandAccentColor(for: colorScheme)
        return HStack(spacing: 6) {
            Image(systemName: "arrow.counterclockwise.circle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(accent)
            Text(text)
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.top, 2)
    }
}
