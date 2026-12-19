import AppKit
import SwiftUI

enum AppTheme: String, CaseIterable, Identifiable, Codable {
    case classic = "classic"
    case dark = "dark"
    case light = "light"

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .classic: return "经典"
        case .dark: return "暗黑"
        case .light: return "洁白"
        }
    }

    var colorScheme: ColorScheme {
        self == .light ? .light : .dark
    }
}

private final class AppThemeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppTheme
    init(_ initial: AppTheme) { value = initial }
    func get() -> AppTheme { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ next: AppTheme) { lock.lock(); value = next; lock.unlock() }
}

@MainActor
final class AppThemeStore: ObservableObject {
    static let defaultsKey = "ktake.appTheme"
    static let shared = AppThemeStore()

    nonisolated fileprivate static let atomicTheme = AppThemeBox(
        AppTheme(rawValue: QAEnvironment.defaults.string(forKey: "ktake.appTheme") ?? "") ?? .classic
    )

    @Published var theme: AppTheme {
        didSet {
            guard theme != oldValue else { return }
            QAEnvironment.defaults.set(theme.rawValue, forKey: Self.defaultsKey)
            Self.atomicTheme.set(theme)
            applySystemAppearance()
        }
    }

    private init() {
        self.theme = Self.atomicTheme.get()
    }

    var colorScheme: ColorScheme { theme.colorScheme }

    func applySystemAppearance() {
        let name: NSAppearance.Name = (theme == .light) ? .aqua : .darkAqua
        NSApp?.appearance = NSAppearance(named: name)
    }

    nonisolated static var currentTheme: AppTheme { atomicTheme.get() }
}

enum StudioTheme {
    private static var t: AppTheme { AppThemeStore.currentTheme }

    static var canvas: Color {
        switch t {
        case .classic: return Color(red: 0.065, green: 0.043, blue: 0.088)
        case .dark:    return Color(red: 0.031, green: 0.035, blue: 0.047)
        case .light:   return Color(red: 0.953, green: 0.961, blue: 0.976)
        }
    }

    static var chrome: Color {
        switch t {
        case .classic: return Color(red: 0.107, green: 0.073, blue: 0.132)
        case .dark:    return Color(red: 0.063, green: 0.071, blue: 0.090)
        case .light:   return Color(red: 1.000, green: 1.000, blue: 1.000)
        }
    }

    static var library: Color {
        switch t {
        case .classic: return Color(red: 0.088, green: 0.059, blue: 0.111)
        case .dark:    return Color(red: 0.047, green: 0.055, blue: 0.071)
        case .light:   return Color(red: 0.969, green: 0.973, blue: 0.984)
        }
    }

    static var inspector: Color {
        switch t {
        case .classic: return Color(red: 0.119, green: 0.085, blue: 0.147)
        case .dark:    return Color(red: 0.075, green: 0.086, blue: 0.110)
        case .light:   return Color(red: 0.980, green: 0.984, blue: 0.992)
        }
    }

    static var inset: Color {
        switch t {
        case .classic: return Color.white.opacity(0.055)
        case .dark:    return Color.white.opacity(0.06)
        case .light:   return Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.055)
        }
    }

    static var separator: Color {
        switch t {
        case .classic: return Color(red: 0.86, green: 0.72, blue: 0.92).opacity(0.14)
        case .dark:    return Color.white.opacity(0.10)
        case .light:   return Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.11)
        }
    }

    static var ink: Color {
        t == .light ? Color(red: 0.08, green: 0.095, blue: 0.14) : .white
    }

    static var primaryButtonInk: Color {
        t == .light ? .white : canvas
    }

    static var accent: Color {
        switch t {
        case .classic: return Color(red: 1.00, green: 0.65, blue: 0.76)
        case .dark:    return Color(red: 1.00, green: 0.38, blue: 0.56)
        case .light:   return Color(red: 0.87, green: 0.18, blue: 0.40)
        }
    }

    static var lyric: Color {
        switch t {
        case .classic: return Color(red: 1.00, green: 0.83, blue: 0.72)
        case .dark:    return Color(red: 1.00, green: 0.88, blue: 0.82)
        case .light:   return Color(red: 0.74, green: 0.16, blue: 0.35)
        }
    }

    static var lyricGlow: Color {
        switch t {
        case .classic: return Color(red: 1.00, green: 0.94, blue: 0.88)
        case .dark:    return Color.white
        case .light:   return Color(red: 0.08, green: 0.095, blue: 0.14)
        }
    }

    static var amber: Color {
        t == .light ? Color(red: 0.79, green: 0.48, blue: 0.04) : Color(red: 1, green: 0.77, blue: 0.42)
    }

    static var live: Color {
        t == .light ? Color(red: 0.88, green: 0.16, blue: 0.29) : Color(red: 1, green: 0.43, blue: 0.51)
    }

    static var lavender: Color {
        switch t {
        case .classic: return Color(red: 0.74, green: 0.58, blue: 1.00)
        case .dark:    return Color(red: 0.61, green: 0.66, blue: 1.00)
        case .light:   return Color(red: 0.42, green: 0.30, blue: 0.90)
        }
    }

    static var violet: Color {
        switch t {
        case .classic: return Color(red: 0.48, green: 0.27, blue: 0.79)
        case .dark:    return Color(red: 0.38, green: 0.45, blue: 0.90)
        case .light:   return Color(red: 0.37, green: 0.24, blue: 0.82)
        }
    }

    static var rose: Color {
        t == .light ? Color(red: 0.86, green: 0.20, blue: 0.44) : Color(red: 1, green: 0.48, blue: 0.67)
    }

    static let quick = Animation.easeOut(duration: 0.17)
    static let stageSpring = Animation.spring(duration: 0.34, bounce: 0.08)

    static var action: LinearGradient {
        switch t {
        case .classic:
            return LinearGradient(
                colors: [amber, Color(red: 1, green: 0.57, blue: 0.64), Color(red: 0.77, green: 0.64, blue: 1)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        case .dark:
            return LinearGradient(
                colors: [Color(red: 1.0, green: 0.38, blue: 0.56), Color(red: 0.56, green: 0.62, blue: 1.0)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        case .light:
            return LinearGradient(
                colors: [Color(red: 0.94, green: 0.24, blue: 0.45), Color(red: 0.48, green: 0.34, blue: 0.92)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        }
    }

    static var stageLight: RadialGradient {
        switch t {
        case .classic:
            return RadialGradient(
                colors: [violet.opacity(0.18), violet.opacity(0.05), .clear],
                center: .top, startRadius: 0, endRadius: 570
            )
        case .dark:
            return RadialGradient(
                colors: [violet.opacity(0.12), violet.opacity(0.03), .clear],
                center: .top, startRadius: 0, endRadius: 570
            )
        case .light:
            return RadialGradient(
                colors: [violet.opacity(0.07), accent.opacity(0.03), .clear],
                center: .top, startRadius: 0, endRadius: 570
            )
        }
    }

    static let appIcon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        .flatMap { NSImage(contentsOf: $0) }
}

struct StudioActionStyle: ButtonStyle {
    enum Emphasis { case primary, quiet, recording }
    var emphasis: Emphasis = .quiet
    var cornerRadius: CGFloat = 9

    func makeBody(configuration: Configuration) -> some View {
        Surface(label: configuration.label, pressed: configuration.isPressed,
                emphasis: emphasis, cornerRadius: cornerRadius)
    }

    private struct Surface<Label: View>: View {
        let label: Label
        let pressed: Bool
        let emphasis: Emphasis
        let cornerRadius: CGFloat
        @ObservedObject private var themeStore = AppThemeStore.shared
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            let _ = themeStore.theme
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            label
                .foregroundStyle(ink)
                .background(fill, in: shape)
                .overlay {
                    shape.strokeBorder(emphasis == .recording ? StudioTheme.live.opacity(0.5) : StudioTheme.separator)
                        .allowsHitTesting(false)
                }
                .overlay {
                    let hoverTint: Color = themeStore.theme == .light ? .black : .white
                    shape.fill(hoverTint.opacity(enabled && (hovered || pressed) ? 0.08 : 0))
                        .allowsHitTesting(false)
                }
                .contentShape(shape)
                .opacity(enabled ? 1 : (themeStore.theme == .light && emphasis == .primary ? 0.64 : 0.42))
                .scaleEffect(!reduceMotion && pressed ? 0.97 : 1)
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : StudioTheme.quick, value: hovered)
                .animation(reduceMotion ? nil : StudioTheme.quick, value: pressed)
        }

        private var ink: Color {
            switch emphasis {
            case .primary: StudioTheme.primaryButtonInk
            case .quiet: StudioTheme.ink
            case .recording: StudioTheme.live
            }
        }

        private var fill: AnyShapeStyle {
            switch emphasis {
            case .primary: AnyShapeStyle(StudioTheme.action)
            case .quiet: AnyShapeStyle(StudioTheme.inset)
            case .recording: AnyShapeStyle(StudioTheme.live.opacity(0.12))
            }
        }
    }
}

private struct StudioSheetModifier: ViewModifier {
    @ObservedObject private var themeStore = AppThemeStore.shared

    func body(content: Content) -> some View {
        let _ = themeStore.theme
        content
            .presentationBackground(StudioTheme.chrome)
            .preferredColorScheme(themeStore.colorScheme)
            .tint(StudioTheme.accent)
    }
}

extension View {
    func studioSheet() -> some View {
        modifier(StudioSheetModifier())
    }
}
