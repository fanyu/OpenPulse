import AppIntents
import Foundation
import WidgetKit

enum WidgetToolOption: String, AppEnum, Sendable {
    case codex = "codex"
    case claudeCode = "claude"
    case antigravity = "antigravity"
    case copilot = "copilot"
    case workbuddy = "workbuddy"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "AI 工具")
    }

    static var caseDisplayRepresentations: [WidgetToolOption: DisplayRepresentation] {
        [
            .codex: DisplayRepresentation(title: "Codex CLI"),
            .claudeCode: DisplayRepresentation(title: "Claude Code"),
            .antigravity: DisplayRepresentation(title: "Antigravity"),
            .copilot: DisplayRepresentation(title: "GitHub Copilot"),
            .workbuddy: DisplayRepresentation(title: "WorkBuddy"),
        ]
    }

    var tool: Tool {
        switch self {
        case .codex: .codex
        case .claudeCode: .claudeCode
        case .antigravity: .antigravity
        case .copilot: .copilot
        case .workbuddy: .workbuddy
        }
    }
}

struct SelectToolWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "选择工具" }
    static var description: IntentDescription { IntentDescription("选择要在小组件中显示的 AI 工具。") }

    @Parameter(title: "工具", default: .codex)
    var tool: WidgetToolOption

    init() {}

    init(tool: WidgetToolOption) {
        self.tool = tool
    }
}

enum WidgetMultiAccountToolOption: String, AppEnum, Sendable {
    case antigravity = "antigravity"
    case codex = "codex"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "多账号工具")
    }

    static var caseDisplayRepresentations: [WidgetMultiAccountToolOption: DisplayRepresentation] {
        [
            .antigravity: DisplayRepresentation(title: "Antigravity (Gemini)"),
            .codex: DisplayRepresentation(title: "Codex CLI"),
        ]
    }

    var tool: Tool {
        switch self {
        case .antigravity: .antigravity
        case .codex: .codex
        }
    }
}

struct SelectAccountsWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "选择多账号工具" }
    static var description: IntentDescription { IntentDescription("在一张小组件中集中查看多个账号的 5 小时余量。") }

    @Parameter(title: "工具", default: .antigravity)
    var tool: WidgetMultiAccountToolOption

    init() {}

    init(tool: WidgetMultiAccountToolOption) {
        self.tool = tool
    }
}

struct RefreshQuotaWidgetIntent: AppIntent {
    static var title: LocalizedStringResource { "刷新配额小组件" }
    static var description: IntentDescription { IntentDescription("从 iCloud 拉取 Mac 端最新配额快照并刷新小组件。") }

    func perform() async throws -> some IntentResult {
        _ = await QuotaWidgetTimelineLoader.loadLatestSnapshot(preferCloudKit: true)
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

struct ToggleMultiAccountWindowIntent: AppIntent {
    static var title: LocalizedStringResource { "切换多账号统计周期" }
    static var description: IntentDescription { IntentDescription("在多账号小组件上快速切换 5H 与 7D（周额度）显示。") }

    @Parameter(title: "工具标识")
    var toolRawValue: String

    init() {
        self.toolRawValue = Tool.antigravity.rawValue
    }

    init(tool: Tool) {
        self.toolRawValue = tool.rawValue
    }

    func perform() async throws -> some IntentResult {
        let tool = Tool(rawValue: toolRawValue) ?? .antigravity
        MultiAccountWindowModeStore.toggle(for: tool)
        WidgetCenter.shared.reloadTimelines(ofKind: OpenPulseAccountsWidget.kind)
        return .result()
    }
}
