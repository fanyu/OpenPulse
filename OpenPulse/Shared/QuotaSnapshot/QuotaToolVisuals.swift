#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Deep Links

enum OpenPulseDeepLink {
    static let scheme = "openpulse"

    static func url(for tool: Tool?) -> URL {
        if let tool {
            return URL(string: "\(scheme)://tool/\(tool.rawValue)")!
        }
        return URL(string: "\(scheme)://overview")!
    }

    static func parseTool(from url: URL) -> Tool? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        if url.host?.lowercased() == "tool" {
            let raw = url.pathComponents.dropFirst().first ?? ""
            return Tool(rawValue: raw)
        }
        return nil
    }
}

// MARK: - Brand & Semantic Palette (Aligned with macOS OpenPulse)

extension Tool {
    var shortDisplayName: String {
        switch self {
        case .codex: "Codex"
        case .claudeCode: "Claude"
        case .copilot: "Copilot"
        case .antigravity: "Antigravity"
        case .workbuddy: "WorkBuddy"
        }
    }

    func brandAccentColor(for colorScheme: ColorScheme) -> Color {
        switch self {
        case .codex:
            return colorScheme == .dark
                ? Color(red: 0.18, green: 0.82, blue: 0.64)
                : Color(red: 0.055, green: 0.61, blue: 0.47)
        case .antigravity:
            return colorScheme == .dark
                ? Color(red: 0.65, green: 0.54, blue: 0.98)
                : Color(red: 0.43, green: 0.28, blue: 0.90)
        case .claudeCode:
            return colorScheme == .dark
                ? Color(red: 0.94, green: 0.54, blue: 0.42)
                : Color(red: 0.85, green: 0.41, blue: 0.27)
        case .copilot:
            return colorScheme == .dark
                ? Color(red: 0.35, green: 0.63, blue: 1.00)
                : Color(red: 0.12, green: 0.42, blue: 0.88)
        case .workbuddy:
            return colorScheme == .dark
                ? Color(red: 0.08, green: 0.84, blue: 0.68)
                : Color(red: 0.02, green: 0.64, blue: 0.50)
        }
    }
}

enum QuotaPalette {
    static func warning(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.96, green: 0.65, blue: 0.14)
            : Color(red: 0.86, green: 0.51, blue: 0.00)
    }

    static func critical(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 1.00, green: 0.36, blue: 0.36)
            : Color(red: 0.86, green: 0.21, blue: 0.21)
    }

    static func barColor(
        fraction: Double?,
        tool: Tool,
        isExhausted: Bool = false,
        colorScheme: ColorScheme
    ) -> Color {
        if isExhausted { return Color.primary.opacity(0.16) }
        guard let fraction, fraction.isFinite else { return Color.primary.opacity(0.16) }
        if fraction <= 0.001 { return Color.primary.opacity(0.16) }
        if fraction < 0.15 { return critical(for: colorScheme) }
        if fraction < 0.40 { return warning(for: colorScheme) }
        return tool.brandAccentColor(for: colorScheme)
    }

    static func statusColor(
        _ status: QuotaHealthStatus,
        tool: Tool,
        colorScheme: ColorScheme
    ) -> Color {
        switch status {
        case .healthy:
            return tool.brandAccentColor(for: colorScheme)
        case .warning:
            return warning(for: colorScheme)
        case .critical, .exhausted:
            return critical(for: colorScheme)
        case .stale:
            return warning(for: colorScheme)
        case .unavailable:
            return .secondary
        }
    }

    static func valueColor(
        fraction: Double?,
        isUnlimited: Bool = false,
        isExhausted: Bool = false,
        colorScheme: ColorScheme
    ) -> Color {
        if isUnlimited { return .primary }
        if isExhausted { return .secondary }
        guard let fraction, fraction.isFinite else { return Color.secondary.opacity(0.55) }
        if fraction < 0.15 { return critical(for: colorScheme) }
        if fraction < 0.40 { return warning(for: colorScheme) }
        return .primary
    }
}

// MARK: - Brand Icon Well (Shared by iOS App & Widgets)

struct QuotaToolIcon: View {
    @Environment(\.colorScheme) private var colorScheme
    let tool: Tool
    var size: CGFloat = 24

    var body: some View {
        if tool == .copilot {
            let squircleSize = size * 0.86
            let cornerRadius = squircleSize * 0.24
            let glyphSize = squircleSize * 0.64
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.17, green: 0.20, blue: 0.26),
                                Color(red: 0.09, green: 0.11, blue: 0.16),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.18 : 0.10), lineWidth: 0.5)
                    }
                    .frame(width: squircleSize, height: squircleSize)

                if UIImage(named: tool.menuBarIconName) != nil {
                    Image(tool.menuBarIconName)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.white)
                        .frame(width: glyphSize, height: glyphSize)
                } else {
                    Image(systemName: tool.iconName)
                        .font(.system(size: glyphSize * 0.72, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: size, height: size)
        } else if UIImage(named: tool.logoImageName) != nil {
            Image(tool.logoImageName)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: tool.iconName)
                .font(.system(size: size * 0.56, weight: .semibold))
                .foregroundStyle(tool.brandAccentColor(for: colorScheme))
                .frame(width: size, height: size)
                .background(
                    tool.brandAccentColor(for: colorScheme).opacity(0.14),
                    in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                )
        }
    }
}

// MARK: - Zero-GeometryReader Luminous Progress Bar

struct QuotaCapsuleFillShape: Shape {
    var fraction: Double
    var minWidth: CGFloat

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard fraction > 0.001, rect.width > 0, rect.height > 0 else { return Path() }
        let clamped = max(0, min(1, fraction))
        let width = min(rect.width, max(minWidth, rect.width * CGFloat(clamped)))
        return Path(
            roundedRect: CGRect(x: 0, y: 0, width: width, height: rect.height),
            cornerRadius: rect.height / 2,
            style: .continuous
        )
    }
}

struct QuotaProgressBar: View {
    @Environment(\.colorScheme) private var colorScheme
    let fraction: Double?
    let color: Color
    var height: CGFloat = 5
    var isExhausted: Bool = false

    private var effectiveFraction: Double {
        guard !isExhausted, let fraction, fraction.isFinite else { return 0 }
        return max(0, min(1, fraction))
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10))

            if effectiveFraction > 0.001 {
                QuotaCapsuleFillShape(fraction: effectiveFraction, minWidth: height)
                    .fill(
                        LinearGradient(
                            colors: [color.opacity(0.82), color],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
            }
        }
        .frame(height: height)
    }
}
#endif
