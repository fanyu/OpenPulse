import SwiftUI

struct QuotaRootView: View {
    @Environment(QuotaAppStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var filterNamespace

    var body: some View {
        @Bindable var bindableStore = store

        NavigationStack {
            Group {
                if let snapshot = store.snapshot, !snapshot.availableToolCards.isEmpty {
                    dashboardScroll(snapshot: snapshot)
                } else {
                    QuotaWaitingView(
                        statusText: store.syncStatusSummary(),
                        errorText: store.lastError,
                        isRefreshing: store.isRefreshing,
                        onRefresh: {
                            Task { await store.refresh(preferCloudKit: true) }
                        },
                        onPreviewWidgets: {
                            store.showingWidgetGuide = true
                        }
                    )
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("OpenPulse")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        store.showingWidgetGuide = true
                    } label: {
                        Image(systemName: "square.grid.2x2")
                    }
                    .accessibilityLabel("小组件预览与说明")

                    Button {
                        Task { await store.refresh(preferCloudKit: true) }
                    } label: {
                        if store.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(store.isRefreshing)
                    .accessibilityLabel("刷新额度")
                }
            }
            .sheet(isPresented: $bindableStore.showingWidgetGuide) {
                WidgetPreviewSheet(
                    snapshot: store.snapshot,
                    onReloadWidgets: { store.reloadWidgetsNow() }
                )
            }
        }
        .task {
            guard !OpenPulseiPhoneApp.isRunningTests else { return }
            store.startObservingExternalChanges()
            await store.refresh(preferCloudKit: false)
        }
    }

    @ViewBuilder
    private func dashboardScroll(snapshot: QuotaSnapshot) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let allCards = snapshot.availableToolCards
            let visibleCards = store.displayedCards

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    syncStatusStrip(snapshot: snapshot, now: now)

                    if allCards.count > 1 {
                        filterBar(cards: allCards)
                    }

                    if store.selectedTool == nil && allCards.count > 1 {
                        overviewGrid(cards: allCards, now: now)
                    }

                    VStack(spacing: 14) {
                        ForEach(visibleCards) { card in
                            QuotaProviderCardView(
                                card: card,
                                snapshotUpdatedAt: snapshot.updatedAt,
                                now: now
                            )
                        }
                    }

                    widgetCalloutCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .refreshable {
                await store.refresh(preferCloudKit: true)
            }
        }
    }

    // MARK: - Sync Status Strip

    private func syncStatusStrip(snapshot: QuotaSnapshot, now: Date) -> some View {
        let isStale = snapshot.isStale(at: now)
        let dotColor: Color = store.lastError != nil
            ? QuotaPalette.warning(for: colorScheme)
            : (isStale ? QuotaPalette.warning(for: colorScheme) : Color.green)

        return HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            Text(snapshot.sourceDeviceID)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text("·")
                .foregroundStyle(.tertiary)

            Text(store.syncStatusSummary(at: now))
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isStale ? QuotaPalette.warning(for: colorScheme) : .secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Text("只读镜像")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06), in: Capsule())
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Filter Bar

    private func filterBar(cards: [ToolQuotaCardSnapshot]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                filterPill(title: "全部", tool: nil)
                ForEach(cards) { card in
                    filterPill(title: card.tool.shortDisplayName, tool: card.tool)
                }
            }
            .padding(3)
            .background(
                Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.055),
                in: Capsule()
            )
        }
    }

    private func filterPill(title: String, tool: Tool?) -> some View {
        let isSelected = store.selectedTool == tool
        let accent = tool?.brandAccentColor(for: colorScheme)

        return Button {
            withAnimation(.snappy(duration: 0.24)) {
                store.selectedTool = (tool != nil && store.selectedTool == tool) ? nil : tool
            }
        } label: {
            HStack(spacing: 5) {
                if let tool {
                    QuotaToolIcon(tool: tool, size: 15)
                        .opacity(isSelected ? 1.0 : 0.78)
                }
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? (accent ?? .primary) : .secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background {
                if isSelected {
                    Capsule()
                        .fill(Color(.secondarySystemGroupedBackground))
                        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.08), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "iosFilterSelection", in: filterNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 2x2 Quick Summary Grid

    private func overviewGrid(cards: [ToolQuotaCardSnapshot], now: Date) -> some View {
        let columns = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
        ]

        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(cards) { card in
                overviewTile(card: card, now: now)
            }
        }
    }

    private func overviewTile(card: ToolQuotaCardSnapshot, now: Date) -> some View {
        let fraction = card.effectivePrimaryFraction(at: now)
        let isExhausted = card.effectiveStatus(at: now) == .exhausted
        let barColor = QuotaPalette.barColor(
            fraction: fraction,
            tool: card.tool,
            isExhausted: isExhausted,
            colorScheme: colorScheme
        )
        let valueColor = QuotaPalette.valueColor(
            fraction: fraction,
            isUnlimited: card.isUnlimited,
            isExhausted: isExhausted,
            colorScheme: colorScheme
        )

        return Button {
            withAnimation(.snappy(duration: 0.24)) {
                store.selectedTool = card.tool
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    QuotaToolIcon(tool: card.tool, size: 20)
                    Text(card.tool.shortDisplayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(card.primaryWindowLabel)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(card.primaryDisplayText(at: now))
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)

                    Spacer(minLength: 4)

                    if let secondary = card.secondaryDisplayText(at: now),
                       let secondaryLabel = card.secondaryWindowLabel {
                        Text("\(secondaryLabel) \(secondary)")
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let resetAt = card.primaryResetAt, resetAt > now {
                        Text(QuotaSnapshotFormatters.compactDate(resetAt, now: now))
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                QuotaProgressBar(
                    fraction: fraction,
                    color: barColor,
                    height: 4.5,
                    isExhausted: isExhausted
                )
            }
            .padding(12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        card.tool.brandAccentColor(for: colorScheme).opacity(colorScheme == .dark ? 0.18 : 0.12),
                        lineWidth: 0.7
                    )
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Widget Callout Footer

    private var widgetCalloutCard: some View {
        Button {
            store.showingWidgetGuide = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("主屏幕与锁屏小组件")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("支持全览卡片、单工具深度监控与锁屏进度环")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Empty / Waiting State

private struct QuotaWaitingView: View {
    @Environment(\.colorScheme) private var colorScheme
    let statusText: String
    let errorText: String?
    let isRefreshing: Bool
    let onRefresh: () -> Void
    let onPreviewWidgets: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer(minLength: 28)

                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.20, green: 0.68, blue: 0.96).opacity(0.20),
                                    Color(red: 0.56, green: 0.44, blue: 0.96).opacity(0.20),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 84, height: 84)

                    Image(systemName: "icloud.and.arrow.down")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.primary)
                }

                VStack(spacing: 8) {
                    Text(statusText)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)

                    Text("iPhone 端仅用于查看所有工具配额与桌面小组件，无需添加或登录账号。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 12)

                if let errorText {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(QuotaPalette.warning(for: colorScheme))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }

                VStack(alignment: .leading, spacing: 12) {
                    stepRow(number: "1", text: "在 Mac 上打开 OpenPulse 并确认已登录同一 iCloud 账号")
                    stepRow(number: "2", text: "Mac 同步任意工具（Codex / Claude / Antigravity / Copilot）额度后会自动推送")
                    stepRow(number: "3", text: "长按 iPhone 主屏幕或锁屏即可添加 OpenPulse 小组件")
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                VStack(spacing: 10) {
                    Button(action: onRefresh) {
                        HStack(spacing: 8) {
                            if isRefreshing {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(isRefreshing ? "正在检查同步..." : "立即检查 iCloud 同步")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRefreshing)

                    Button(action: onPreviewWidgets) {
                        Label("预览小组件样式", systemImage: "square.grid.2x2")
                            .fontWeight(.medium)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
        }
        .refreshable {
            onRefresh()
        }
    }

    private func stepRow(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(.tint)
                .frame(width: 22, height: 22)
                .background(Color.accentColor.opacity(0.14), in: Circle())

            Text(text)
                .font(.system(size: 13.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
