#if os(macOS)
import AppKit
import StudioContract
import SwiftUI

public extension StudioAppearance {
    var resolvedColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Synchronizes AppKit's `NSApp.appearance` and every open window's appearance with the
/// selected `StudioAppearance`. Without this, `.preferredColorScheme(.light)` on a Mac
/// running macOS Dark Mode leaves `NSVisualEffectView` materials, Pickers, TextFields,
/// and dynamic AppKit text rendering in Dark Mode on top of the bright Light backdrop.
@MainActor
public func applyStudioAppearance(_ appearance: StudioAppearance) {
    let target = appearance.nsAppearance
    if let app = NSApp {
        app.appearance = target
        for window in app.windows {
            window.appearance = target
        }
    }
}

/// High-contrast semantic colors tuned specifically for frosted glass surfaces over 4K
/// Dark and Light backdrops (meeting WCAG AA in both modes).
public enum StudioAdaptiveColors {
    public static func success(for scheme: ColorScheme) -> Color {
        scheme == .light
            ? Color(red: 0.05, green: 0.48, blue: 0.24)
            : Color(red: 0.30, green: 0.85, blue: 0.52)
    }

    public static func warning(for scheme: ColorScheme) -> Color {
        scheme == .light
            ? Color(red: 0.68, green: 0.34, blue: 0.02)
            : Color(red: 1.0, green: 0.68, blue: 0.26)
    }

    public static func error(for scheme: ColorScheme) -> Color {
        scheme == .light
            ? Color(red: 0.74, green: 0.14, blue: 0.16)
            : Color(red: 1.0, green: 0.42, blue: 0.44)
    }

    public static func subSurface(for scheme: ColorScheme) -> Color {
        scheme == .light
            ? Color.white.opacity(0.68)
            : Color.white.opacity(0.06)
    }

    public static func subBorder(for scheme: ColorScheme) -> Color {
        scheme == .light
            ? Color.black.opacity(0.12)
            : Color.white.opacity(0.14)
    }

    public static func fieldSurface(for scheme: ColorScheme) -> Color {
        scheme == .light
            ? Color.white.opacity(0.86)
            : Color.black.opacity(0.28)
    }

    public static func pillMutedBg(for scheme: ColorScheme) -> Color {
        scheme == .light
            ? Color.black.opacity(0.08)
            : Color.white.opacity(0.11)
    }
}

public struct StudioGlassModifier: ViewModifier {
    let tint: GlassTint
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isLight = colorScheme == .light
        let shadowOpacity: Double = isLight ? 0.12 : 0.38

        content
            .background(frostLayer(isLight: isLight), in: shape)
            .background(backgroundMaterial, in: shape)
            .overlay(
                // Subtle diagonal liquid-glass specular sheen (non-blocking, zero readability wash-out)
                LinearGradient(
                    stops: [
                        .init(color: Color.white.opacity(isLight ? 0.28 : 0.10), location: 0.0),
                        .init(color: Color.white.opacity(isLight ? 0.08 : 0.03), location: 0.32),
                        .init(color: Color.clear, location: 0.58),
                        .init(color: Color.white.opacity(isLight ? 0.05 : 0.02), location: 1.0)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .clipShape(shape)
                .allowsHitTesting(false)
            )
            .overlay(
                // Crisp outer border so cards stay sharply defined in Light and Dark mode
                shape.strokeBorder(
                    LinearGradient(
                        colors: isLight
                            ? [
                                Color.white.opacity(0.92),
                                Color.black.opacity(0.14),
                                Color.black.opacity(0.10)
                            ]
                            : [
                                Color.white.opacity(0.32),
                                Color.white.opacity(0.12),
                                Color.white.opacity(0.08)
                            ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
            )
            .shadow(color: Color.black.opacity(shadowOpacity), radius: 18, x: 0, y: 9)
    }

    private var backgroundMaterial: AnyShapeStyle {
        switch tint {
        case .balanced:
            return AnyShapeStyle(.regularMaterial)
        case .clear:
            return AnyShapeStyle(.thinMaterial)
        case .smoke:
            return AnyShapeStyle(.thickMaterial)
        }
    }

    private func frostLayer(isLight: Bool) -> Color {
        if isLight {
            // High-clarity frosted ivory glass so dark text/controls remain razor-sharp
            // even over dark details in the Light 4K artwork.
            switch tint {
            case .balanced: return Color(red: 0.97, green: 0.98, blue: 0.99).opacity(0.82)
            case .clear: return Color(red: 0.98, green: 0.99, blue: 1.0).opacity(0.68)
            case .smoke: return Color(red: 0.96, green: 0.97, blue: 0.99).opacity(0.91)
            }
        } else {
            switch tint {
            case .balanced: return Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.52)
            case .clear: return Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.32)
            case .smoke: return Color(red: 0.05, green: 0.07, blue: 0.10).opacity(0.72)
            }
        }
    }
}

public extension View {
    func studioGlass(tint: GlassTint = .balanced, cornerRadius: CGFloat = 18) -> some View {
        modifier(StudioGlassModifier(tint: tint, cornerRadius: cornerRadius))
    }
}

/// Compact Light / Dark toggle pill synced across Studio Hub, Shakespeare, and Render.
public struct StudioThemeToggle: View {
    @Binding public var appearance: StudioAppearance
    public var onChange: ((StudioAppearance) -> Void)?
    @Environment(\.colorScheme) private var systemScheme

    public init(appearance: Binding<StudioAppearance>, onChange: ((StudioAppearance) -> Void)? = nil) {
        self._appearance = appearance
        self.onChange = onChange
    }

    private var isDarkActive: Bool {
        switch appearance {
        case .dark: return true
        case .light: return false
        case .system: return systemScheme == .dark
        }
    }

    public var body: some View {
        let isLight = !isDarkActive
        HStack(spacing: 2) {
            toggleButton(title: "Light", icon: "sun.max.fill", active: isLight, isLightSurface: isLight) {
                appearance = .light
                applyStudioAppearance(.light)
                onChange?(.light)
            }
            toggleButton(title: "Dark", icon: "moon.fill", active: isDarkActive, isLightSurface: isLight) {
                appearance = .dark
                applyStudioAppearance(.dark)
                onChange?(.dark)
            }
        }
        .padding(3)
        .background(
            isLight ? Color.white.opacity(0.72) : Color.black.opacity(0.32),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(StudioAdaptiveColors.subBorder(for: isLight ? .light : .dark), lineWidth: 0.85)
        )
    }

    private func toggleButton(
        title: String,
        icon: String,
        active: Bool,
        isLightSurface: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let pillShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: active ? .semibold : .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                active
                    ? AnyShapeStyle(Color.accentColor.opacity(isLightSurface ? 0.22 : 0.30))
                    : AnyShapeStyle(Color.clear),
                in: pillShape
            )
            .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.78))
            .contentShape(pillShape)
        }
        .buttonStyle(.plain)
        .help("\(title) theme")
    }
}
#endif
