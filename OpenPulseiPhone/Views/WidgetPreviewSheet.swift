import SwiftUI

struct WidgetPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let snapshot: QuotaSnapshot?
    let onReloadWidgets: () -> Void

    @State private var previewTool: Tool = .codex
    @State private var multiAccountMode: MultiAccountWindowMode = .fiveHour
    @State private var didReload = false

    private var effectiveSnapshot: QuotaSnapshot {
        snapshot ?? QuotaSnapshot.previewSample()
    }

    private var isUsingSample: Bool {
        snapshot == nil
    }

    var body: some View {
        let now = Date()

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if isUsingSample {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(.tint)
                            Text("当前展示示例数据，Mac 同步后小组件将自动切换为你的真实额度。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    sectionHeader(title: "多账号额度监控", subtitle: "轻点小组件顶部的 5H / 7D 按钮可直接切换统计周期（Antigravity 仅看 Gemini）")

                    if let agCard = effectiveSnapshot.card(for: .antigravity) ?? effectiveSnapshot.card(for: .codex) {
                        let agAccent = agCard.tool.brandAccentColor(for: colorScheme)
                        widgetFrame(
                            width: nil,
                            height: 164,
                            accent: agAccent,
                            label: "中号 4×2 · 多账号竖向液位柱（轻点顶部 5H/7D 可切换）"
                        ) {
                            MultiAccountFiveHourMediumContent(
                                tool: agCard.tool,
                                card: agCard,
                                snapshotUpdatedAt: effectiveSnapshot.updatedAt,
                                now: now,
                                mode: multiAccountMode
                            ) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        multiAccountMode = multiAccountMode.toggled
                                    }
                                } label: {
                                    MultiAccountModePillLabel(mode: multiAccountMode, accent: agAccent, compact: false)
                                }
                                .buttonStyle(.plain)
                            } refreshButton: {
                                previewRefreshIcon
                            }
                        }

                        HStack(alignment: .top, spacing: 12) {
                            widgetFrame(
                                width: nil,
                                height: 164,
                                accent: agAccent,
                                label: "小号 2×2 · 5 账号列表"
                            ) {
                                MultiAccountFiveHourSmallContent(
                                    tool: agCard.tool,
                                    card: agCard,
                                    snapshotUpdatedAt: effectiveSnapshot.updatedAt,
                                    now: now,
                                    mode: multiAccountMode
                                ) {
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            multiAccountMode = multiAccountMode.toggled
                                        }
                                    } label: {
                                        MultiAccountModePillLabel(mode: multiAccountMode, accent: agAccent, compact: true)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            widgetFrame(width: nil, height: 164, label: "小号 2×2 · 全工具四宫格") {
                                OverviewSmallWidgetContent(snapshot: effectiveSnapshot, now: now)
                            }
                        }
                    }

                    sectionHeader(title: "全览小组件", subtitle: "全贴边 Bento 布局，一屏速览全部 AI 工具")

                    widgetFrame(width: nil, height: 164, label: "中号 4×2 · 四工具遥测面板") {
                        OverviewMediumWidgetContent(snapshot: effectiveSnapshot, now: now, enableLinks: false) {
                            previewRefreshIcon
                        }
                    }

                    widgetFrame(width: nil, height: 356, label: "大号 4×4 · 全工具仪表盘") {
                        OverviewLargeWidgetContent(snapshot: effectiveSnapshot, now: now, enableLinks: false) {
                            previewRefreshIcon
                        }
                    }

                    sectionHeader(title: "单工具深度小组件", subtitle: "长按小组件 → 编辑小组件，可自由切换任意工具")

                    Picker("工具", selection: $previewTool) {
                        ForEach(Tool.allCases.filter(\.supportsQuota), id: \.self) { tool in
                            Text(tool.shortDisplayName).tag(tool)
                        }
                    }
                    .pickerStyle(.segmented)

                    if let card = effectiveSnapshot.card(for: previewTool) ?? effectiveSnapshot.availableToolCards.first {
                        widgetFrame(
                            width: nil,
                            height: 164,
                            accent: card.tool.brandAccentColor(for: colorScheme),
                            label: "中号单工具 · \(card.tool.displayName)"
                        ) {
                            SingleToolMediumWidgetContent(
                                tool: card.tool,
                                card: card,
                                snapshotUpdatedAt: effectiveSnapshot.updatedAt,
                                now: now
                            ) {
                                previewRefreshIcon
                            }
                        }
                    }

                    sectionHeader(title: "如何添加到桌面或锁屏", subtitle: "数据通过 iCloud 自动同步，支持轻点刷新")

                    VStack(alignment: .leading, spacing: 10) {
                        guideRow(icon: "plus.app", title: "主屏幕小组件", detail: "长按主屏幕空白处 → 点左上角「+」→ 搜索 OpenPulse，选择全览或单工具组件。")
                        guideRow(icon: "lock.iphone", title: "锁屏小组件", detail: "长按锁屏 → 自定义 → 添加圆形进度环、矩形双窗口或顶部行内提示。")
                        guideRow(icon: "arrow.triangle.2.circlepath", title: "自动保持最新", detail: "Mac 端每次同步配额都会写入 iCloud；也可直接轻点小组件右上角按钮手动刷新。")
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    Button {
                        onReloadWidgets()
                        withAnimation { didReload = true }
                    } label: {
                        Label(didReload ? "已触发小组件刷新" : "立即刷新全部小组件", systemImage: didReload ? "checkmark.circle.fill" : "arrow.clockwise")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(16)
                .padding(.bottom, 20)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("小组件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private var previewRefreshIcon: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .background(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07), in: Circle())
    }

    private func sectionHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func guideRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func widgetFrame<Content: View>(
        width: CGFloat?,
        height: CGFloat,
        accent: Color? = nil,
        label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
                .frame(maxWidth: width ?? .infinity)
                .frame(width: width, height: height)
                .background {
                    WidgetSurfaceStyle.canvasGradient(for: colorScheme, accent: accent)
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.10), radius: 10, y: 4)

            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
        }
    }
}
