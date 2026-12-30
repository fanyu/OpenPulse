import SwiftUI
import AppKit
import SwiftData

@main
struct OpenPulseApp: App {
    @NSApplicationDelegateAdaptor(StatusBarAppDelegate.self) private var statusBarDelegate
    private let appStore = AppStore.shared

    init() {
        guard !AppStore.isRunningTests else { return }
        let defaults = UserDefaults.standard
        let migrationKey = "menubar.toolOrder.codexFirstMigrated"
        if !defaults.bool(forKey: migrationKey) {
            if let currentOrder = defaults.string(forKey: "menubar.toolOrder") {
                var parts = currentOrder.components(separatedBy: ",")
                if let claudeIndex = parts.firstIndex(of: "claude"),
                   let codexIndex = parts.firstIndex(of: "codex"),
                   claudeIndex < codexIndex {
                    parts.swapAt(claudeIndex, codexIndex)
                    defaults.set(parts.joined(separator: ","), forKey: "menubar.toolOrder")
                }
            }
            defaults.set(true, forKey: migrationKey)
        }

        Task { @MainActor in
            AppStore.shared.startSync()
            GlobalHotkeyService.shared.applyFromDefaults()
        }
    }

    var body: some Scene {
        Window("OpenPulse", id: "main") {
            MainWindowView()
                .environment(appStore)
                .modelContainer(appStore.modelContainer)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 780)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

@MainActor
final class StatusBarAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let appStore = AppStore.shared
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var refreshTimer: Timer?
    private var userDefaultsObserver: NSObjectProtocol?
    private var lastSnapshot: StatusBarSnapshot?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private let imageRenderer = StatusBarImageRenderer()
    private var userDefaultsDebounceTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !AppStore.isRunningTests else { return }
        let controller = NSHostingController(
            rootView: MenuBarView()
                .environment(appStore)
                .modelContainer(appStore.modelContainer)
        )
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.image = nil
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.imagePosition = .imageOnly
            GlobalHotkeyService.shared.registerStatusBarButton(button)
        }

        // Inject handlers so the global hotkey uses the same NSPopover.show() path as clicking the icon.
        GlobalHotkeyService.shared.toggleHandler = { [weak self] in self?.togglePopover(nil) }
        GlobalHotkeyService.shared.closeHandler  = { [weak self] in self?.popover.performClose(nil) }

        refreshStatusItem()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatusItem()
            }
        }
        userDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Debounce: UserDefaults fires on every @AppStorage write; batch into one refresh.
            Task { @MainActor [weak self] in
                self?.userDefaultsDebounceTask?.cancel()
                self?.userDefaultsDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    self?.refreshStatusItem()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        appStore.syncService?.stop()
        refreshTimer?.invalidate()
        refreshTimer = nil
        userDefaultsDebounceTask?.cancel()
        userDefaultsDebounceTask = nil
        removeClickMonitors()
        if let userDefaultsObserver {
            NotificationCenter.default.removeObserver(userDefaultsObserver)
            self.userDefaultsObserver = nil
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            refreshStatusItem(force: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            installClickMonitors()
            Task { @MainActor [weak self] in
                await self?.appStore.syncService?.refreshTodayUsageIfNeeded()
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removeClickMonitors()
        refreshStatusItem(force: true)
    }

    private func refreshStatusItem(force: Bool = false) {
        guard let button = statusItem?.button else { return }
        if popover.isShown && !force {
            return
        }

        let snapshot = StatusBarSnapshot.build(appStore: appStore)
        if !force, snapshot == lastSnapshot {
            return
        }

        let rendered = imageRenderer.render(snapshot: snapshot)
        button.image = rendered.image
        button.title = ""
        button.attributedTitle = NSAttributedString(string: "")
        let targetWidth = ceil(rendered.size.width)
        if let statusItem, abs(statusItem.length - targetWidth) > 0.5 {
            statusItem.length = targetWidth
        }
        lastSnapshot = snapshot
    }

    private func installClickMonitors() {
        removeClickMonitors()

        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleOutsideClick(event)
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleOutsideClick(event)
            }
        }
    }

    private func removeClickMonitors() {
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }

    private func handleOutsideClick(_ event: NSEvent) {
        guard popover.isShown else { return }
        guard let button = statusItem?.button else {
            popover.performClose(nil)
            return
        }

        if let popoverWindow = popover.contentViewController?.view.window,
           event.window === popoverWindow {
            return
        }

        if let eventWindow = event.window {
            let locationInWindow = event.locationInWindow
            let locationInButton = button.convert(locationInWindow, from: nil)
            if button.bounds.contains(locationInButton) {
                return
            }

            if let popoverWindow = popover.contentViewController?.view.window {
                let locationOnScreen = eventWindow.convertPoint(toScreen: locationInWindow)
                if popoverWindow.frame.contains(locationOnScreen) {
                    return
                }
            }
        }

        popover.performClose(nil)
    }
}

@MainActor
private struct StatusBarRenderedImage {
    let image: NSImage
    let size: NSSize
}

@MainActor
private final class StatusBarImageRenderer {
    private let iconSize = NSSize(width: 14, height: 14)
    private let itemSpacing: CGFloat = 10
    private let iconTextSpacing: CGFloat = 2
    private let horizontalPadding: CGFloat = 7
    private let textFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    private let topFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .bold)
    private let bottomFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .bold)
    private let verticalIconSize = NSSize(width: 10, height: 10)
    private let verticalItemSpacing: CGFloat = 7
    private let verticalHorizontalPadding: CGFloat = 5
    private let verticalTextFont = NSFont.monospacedSystemFont(ofSize: 8, weight: .bold)

    func render(snapshot: StatusBarSnapshot) -> StatusBarRenderedImage {
        switch snapshot {
        case .compact(items: let items):
            return renderCompact(items: items)
        case .vertical(items: let items):
            return renderVertical(items: items)
        case .classic(lines: let lines):
            return renderClassic(lines: lines)
        }
    }

    private func renderCompact(items: [StatusBarCompactItem]) -> StatusBarRenderedImage {
        if items.isEmpty {
            return renderClassic(lines: [])
        }
        var totalWidth = horizontalPadding * 2
        for (index, item) in items.enumerated() {
            if index > 0 { totalWidth += itemSpacing }
            totalWidth += iconSize.width + iconTextSpacing
            let text = item.fiveHourPercent as NSString
            totalWidth += ceil(text.size(withAttributes: textAttributes).width)
        }

        let height = NSStatusBar.system.thickness
        let image = NSImage(size: NSSize(width: max(28, totalWidth), height: height))
        image.lockFocus()
        defer { image.unlockFocus() }

        let rect = NSRect(origin: .zero, size: image.size)
        NSColor.clear.set()
        rect.fill()

        var x = horizontalPadding
        for item in items {
            let icon = NSImage(named: item.logoImageName)
                ?? NSImage(named: "AntigravityLogo")
                ?? NSImage(systemSymbolName: "atom", accessibilityDescription: nil)
            if let icon {
                let iconRect = NSRect(
                    origin: NSPoint(x: x, y: floor((height - iconSize.height) / 2)),
                    size: iconSize
                )
                icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
            }
            x += iconSize.width + iconTextSpacing

            let text = item.fiveHourPercent as NSString
            let textSize = text.size(withAttributes: textAttributes)
            let textY = floor((height - textSize.height) / 2)
            text.draw(at: NSPoint(x: x, y: textY), withAttributes: textAttributes)
            x += ceil(textSize.width) + itemSpacing
        }

        image.isTemplate = true
        return StatusBarRenderedImage(image: image, size: NSSize(width: totalWidth, height: height))
    }

    private func renderClassic(lines: [String]) -> StatusBarRenderedImage {
        let topText = lines[safe: 0] ?? ""
        let bottomText = lines[safe: 1] ?? ""
        let hasText = !topText.isEmpty || !bottomText.isEmpty

        let topAttributes: [NSAttributedString.Key: Any] = [.font: topFont, .foregroundColor: NSColor.black]
        let bottomAttributes: [NSAttributedString.Key: Any] = [.font: bottomFont, .foregroundColor: NSColor.black]
        let topSize = (topText as NSString).size(withAttributes: topAttributes)
        let bottomSize = (bottomText as NSString).size(withAttributes: bottomAttributes)
        let textWidth = ceil(max(topSize.width, bottomSize.width))

        let appIconSize = NSSize(width: 17, height: 17)
        let spacing: CGFloat = 6
        let width = max(28, horizontalPadding + appIconSize.width + (hasText ? spacing + textWidth : 0) + horizontalPadding)
        let height = NSStatusBar.system.thickness
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        defer { image.unlockFocus() }

        let rect = NSRect(origin: .zero, size: image.size)
        NSColor.clear.set()
        rect.fill()

        let iconOrigin = NSPoint(x: horizontalPadding, y: floor((rect.height - appIconSize.height) / 2))
        if let icon = NSImage(named: "MenuBarIcon") {
            let iconRect = NSRect(origin: iconOrigin, size: appIconSize)
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
        }

        if hasText {
            let textX = horizontalPadding + appIconSize.width + spacing
            let topY = floor(rect.midY + 1.5)
            let bottomY = floor(rect.midY - bottomSize.height - 1.5)
            (topText as NSString).draw(at: NSPoint(x: textX, y: topY), withAttributes: topAttributes)
            (bottomText as NSString).draw(at: NSPoint(x: textX, y: bottomY), withAttributes: bottomAttributes)
        }

        image.isTemplate = true
        return StatusBarRenderedImage(image: image, size: NSSize(width: width, height: height))
    }
    private func renderVertical(items: [StatusBarCompactItem]) -> StatusBarRenderedImage {
        if items.isEmpty {
            return renderClassic(lines: [])
        }
        var totalWidth = verticalHorizontalPadding * 2
        for (index, item) in items.enumerated() {
            if index > 0 { totalWidth += verticalItemSpacing }
            let text = item.fiveHourPercent.trimmingCharacters(in: .whitespaces) as NSString
            let textWidth = ceil(text.size(withAttributes: verticalTextAttributes).width)
            totalWidth += max(20.0, textWidth, verticalIconSize.width)
        }

        let height = NSStatusBar.system.thickness
        let image = NSImage(size: NSSize(width: max(28, totalWidth), height: height))
        image.lockFocus()
        defer { image.unlockFocus() }

        let rect = NSRect(origin: .zero, size: image.size)
        NSColor.clear.set()
        rect.fill()

        let iconHeight: CGFloat = verticalIconSize.height
        let bottomMargin: CGFloat = max(0, floor((height - 21.0) / 2) + 0.5)
        let textY = bottomMargin
        let iconY = height - iconHeight - bottomMargin

        var x = verticalHorizontalPadding
        for item in items {
            let text = item.fiveHourPercent.trimmingCharacters(in: .whitespaces) as NSString
            let textSize = text.size(withAttributes: verticalTextAttributes)
            let textWidth = ceil(textSize.width)
            let columnWidth = max(20.0, textWidth, verticalIconSize.width)

            let icon = NSImage(named: item.logoImageName)
                ?? NSImage(named: "AntigravityLogo")
                ?? NSImage(systemSymbolName: "atom", accessibilityDescription: nil)
            if let icon {
                let iconX = x + floor((columnWidth - verticalIconSize.width) / 2)
                let iconRect = NSRect(
                    origin: NSPoint(x: iconX, y: iconY),
                    size: verticalIconSize
                )
                icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
            }

            let textX = x + floor((columnWidth - textWidth) / 2)
            text.draw(at: NSPoint(x: textX, y: textY), withAttributes: verticalTextAttributes)

            x += columnWidth + verticalItemSpacing
        }

        image.isTemplate = true
        return StatusBarRenderedImage(image: image, size: NSSize(width: totalWidth, height: height))
    }

    private var verticalTextAttributes: [NSAttributedString.Key: Any] {
        [.font: verticalTextFont, .foregroundColor: NSColor.black]
    }

    private var textAttributes: [NSAttributedString.Key: Any] {
        [.font: textFont, .foregroundColor: NSColor.black]
    }
}

@MainActor
private enum StatusBarSnapshot: Equatable {
    case compact(items: [StatusBarCompactItem])
    case vertical(items: [StatusBarCompactItem])
    case classic(lines: [String])

    static func build(appStore: AppStore) -> StatusBarSnapshot {
        let style = UserDefaults.standard.string(forKey: "menubar.displayStyle") ?? "compact"
        let tools = Tool.menuBarTitleQuotaTools(
            displayStyle: style,
            titleQuotaToolsRaw: UserDefaults.standard.string(forKey: "menubar.titleQuotaTools"),
            toolOrderRaw: UserDefaults.standard.string(forKey: "menubar.toolOrder")
        )

        if style == "compact" || style == "vertical" {
            let items = tools.map { StatusBarCompactItem.build(tool: $0, appStore: appStore) }
            return style == "vertical" ? .vertical(items: items) : .compact(items: items)
        }

        // classic
        let items = tools.map { StatusBarClassicItem.build(tool: $0, appStore: appStore) }

        let lines: [String]
        if let item = items.first, items.count == 1 {
            lines = item.singleToolLines
        } else {
            lines = items.map(\.multiToolLine)
        }
        return .classic(lines: lines)
    }
}

@MainActor
private struct StatusBarCompactItem: Equatable {
    let logoImageName: String
    let fiveHourPercent: String

    static func build(tool: Tool, appStore: AppStore) -> StatusBarCompactItem {
        switch tool {
        case .codex:
            let account = appStore.syncService?.latestCodexAccounts.first(where: \.isCurrent)
                ?? appStore.syncService?.latestCodexAccounts.first
            let window = account?.limits?.fiveHourWindow ?? account?.limits?.oneWeekWindow ?? account?.limits?.primary
            let percent = window?.usedPercent.map { max(0, 100 - Int($0.rounded())) }
            return StatusBarCompactItem(logoImageName: tool.menuBarIconName, fiveHourPercent: format(percent))
        case .claudeCode:
            let percent = appStore.syncService?.latestClaudeUsage?.effectiveRemainingPercent
            return StatusBarCompactItem(logoImageName: tool.menuBarIconName, fiveHourPercent: format(percent))
        case .antigravity:
            let hiddenEmails = Set((UserDefaults.standard.string(forKey: "ag.hiddenAccountEmails") ?? "")
                .components(separatedBy: ",")
                .filter { !$0.isEmpty })
            let accounts = (appStore.syncService?.latestAntigravityAccounts ?? [])
                .filter { !hiddenEmails.contains($0.email) }
            let percent = AGAccountQuota.effectiveMenuBarFiveHourPercent(across: accounts)
            return StatusBarCompactItem(logoImageName: tool.menuBarIconName, fiveHourPercent: format(percent))
        case .copilot:
            let percent = CopilotSnapshot.menuBarRemainingPercent(
                from: appStore.syncService?.latestCopilotSnapshots,
                resetAt: appStore.syncService?.latestCopilotResetAt
            )
            return StatusBarCompactItem(logoImageName: tool.menuBarIconName, fiveHourPercent: format(percent))
        case .workbuddy:
            let percent = appStore.syncService?.latestWorkBuddyQuota?.remainingPercent
            return StatusBarCompactItem(logoImageName: tool.menuBarIconName, fiveHourPercent: format(percent))
        }
    }

    private static func format(_ value: Int?) -> String {
        guard let value else { return " --%" }
        return String(format: "%3d%%", value)
    }
}

@MainActor
private struct StatusBarClassicItem: Equatable {
    let shortLabel: String
    let fiveHourText: String
    let sevenDayText: String?

    var singleToolLines: [String] {
        if let sevenDayText {
            return ["5H \(fiveHourText)", "7D \(sevenDayText)"]
        }
        return [shortLabel, fiveHourText]
    }

    var multiToolLine: String {
        if let sevenDayText {
            return "\(shortLabel) \(fiveHourText) \(sevenDayText)"
        }
        return "\(shortLabel) \(fiveHourText)"
    }

    static func build(tool: Tool, appStore: AppStore) -> StatusBarClassicItem {
        switch tool {
        case .codex:
            let account = appStore.syncService?.latestCodexAccounts.first(where: \.isCurrent)
                ?? appStore.syncService?.latestCodexAccounts.first
            let fiveHour = account?.limits?.fiveHourWindow?.usedPercent.map { max(0, 100 - Int($0.rounded())) }
            let sevenDay = account?.limits?.oneWeekWindow?.usedPercent.map { max(0, 100 - Int($0.rounded())) }
            return StatusBarClassicItem(shortLabel: "CX", fiveHourText: format(fiveHour), sevenDayText: format(sevenDay))
        case .claudeCode:
            let fiveHour = appStore.syncService?.latestClaudeUsage?.fiveHour?.utilization.map { max(0, 100 - Int($0.rounded())) }
            let sevenDay = appStore.syncService?.latestClaudeUsage?.sevenDay?.utilization.map { max(0, 100 - Int($0.rounded())) }
            return StatusBarClassicItem(shortLabel: "CC", fiveHourText: format(fiveHour), sevenDayText: format(sevenDay))
        case .antigravity:
            let hiddenEmails = Set((UserDefaults.standard.string(forKey: "ag.hiddenAccountEmails") ?? "")
                .components(separatedBy: ",")
                .filter { !$0.isEmpty })
            let accounts = (appStore.syncService?.latestAntigravityAccounts ?? [])
                .filter { !hiddenEmails.contains($0.email) }
            let fiveHour = AGAccountQuota.effectiveMenuBarFiveHourPercent(across: accounts)
            let proAccounts = accounts.filter(\.isPaid)
            let target = proAccounts.isEmpty ? accounts : proAccounts
            let sevenDay = AGAccountQuota.averageWeeklyGeminiPercent(across: target)
                ?? AGAccountQuota.averageWeekly3PPercent(across: target)
            return StatusBarClassicItem(shortLabel: "AG", fiveHourText: format(fiveHour), sevenDayText: format(sevenDay))
        case .copilot:
            let percent = CopilotSnapshot.menuBarRemainingPercent(
                from: appStore.syncService?.latestCopilotSnapshots,
                resetAt: appStore.syncService?.latestCopilotResetAt
            )
            return StatusBarClassicItem(shortLabel: "CP", fiveHourText: format(percent), sevenDayText: nil)
        case .workbuddy:
            let percent = appStore.syncService?.latestWorkBuddyQuota?.remainingPercent
            return StatusBarClassicItem(shortLabel: "WB", fiveHourText: format(percent), sevenDayText: nil)
        }
    }

    private static func format(_ value: Int?) -> String {
        guard let value else { return " --%" }
        return String(format: "%3d%%", value)
    }
}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
