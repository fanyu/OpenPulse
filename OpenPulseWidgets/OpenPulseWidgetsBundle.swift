import SwiftUI
import WidgetKit

@main
struct OpenPulseWidgetsBundle: WidgetBundle {
    var body: some Widget {
        OpenPulseOverviewWidget()
        OpenPulseAccountsWidget()
        OpenPulseToolWidget()
    }
}

struct OpenPulseAccountsWidget: Widget {
    nonisolated static let kind = "OpenPulseAccountsWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: Self.kind,
            intent: SelectAccountsWidgetIntent.self,
            provider: MultiAccountQuotaTimelineProvider()
        ) { entry in
            MultiAccountWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("多账号额度监控")
        .description("一屏并排查看全部账号额度，轻点顶部 5H / 7D 按钮即时切换（Antigravity 仅显示 Gemini，支持 Codex 多账号）。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct OpenPulseOverviewWidget: Widget {
    static let kind = "OpenPulseOverviewWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(
            kind: Self.kind,
            provider: OverviewQuotaTimelineProvider()
        ) { entry in
            OverviewWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("全部额度总览")
        .description("在一张小组件中同时查看 Codex、Claude、Antigravity 与 Copilot 剩余配额。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct OpenPulseToolWidget: Widget {
    static let kind = "OpenPulseToolWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: Self.kind,
            intent: SelectToolWidgetIntent.self,
            provider: SingleToolQuotaTimelineProvider()
        ) { entry in
            SingleToolWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("单工具配额监控")
        .description("自由选择任意一个 AI 工具，支持主屏幕与锁屏显示 5H/7D 详细余量与重置倒计时。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ])
        .contentMarginsDisabled()
    }
}
