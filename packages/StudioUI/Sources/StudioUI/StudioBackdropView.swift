#if os(macOS)
import AppKit
import StudioContract
import SwiftUI

public enum AppWallpaper: String, Sendable, CaseIterable {
    case hub
    case shakespeare
    case render

    public var label: String {
        switch self {
        case .hub: return "Studio Hub · Custom"
        case .shakespeare: return "Shakespeare · Custom"
        case .render: return "Render · Custom"
        }
    }
}

@MainActor
public enum StudioBackdropAssets {
    private static var images: [String: NSImage] = [:]

    public static func url(named name: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: "jpg")
    }

    public static func image(named name: String) -> NSImage? {
        if let cached = images[name] { return cached }
        guard let url = url(named: name),
              let img = NSImage(contentsOf: url) else {
            return nil
        }
        images[name] = img
        return img
    }
}

/// Full-bleed pixel-aligned 4K UHD (3840x2160, 4:4:4 chroma) Dark/Light backdrop
/// cross-fading between `backdrop.jpg` (Dark) and `backdrop-light.jpg` (Light) at native
/// Retina resolution with zero contrast/saturation adjustments and no scrim wash-out.
/// Applies an ultra-subtle GPU-composited ambient breath when idle, freezing cleanly to
/// 1.0x whenever `isPaused` (AI worker active) or macOS Reduce Motion is enabled.
public struct StudioBackdropView: View {
    public let app: AppWallpaper
    public let isPaused: Bool
    public let peekArt: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @BrokeshViewState private var breathePhase: Bool = false

    public init(app: AppWallpaper, isPaused: Bool = false, peekArt: Bool = false) {
        self.app = app
        self.isPaused = isPaused
        self.peekArt = peekArt
    }

    private var isLight: Bool { colorScheme == .light }
    private var shouldAnimate: Bool { !isPaused && !reduceMotion }

    public var body: some View {
        ZStack {
            isLight ? Color.white : Color.black

            layer(named: "backdrop", visible: !isLight)
            layer(named: "backdrop-light", visible: isLight)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: isLight)
        .onAppear { syncMotion() }
        .onChange(of: shouldAnimate) { _, _ in syncMotion() }
    }

    private func syncMotion() {
        breathePhase = shouldAnimate
    }

    @ViewBuilder
    private func layer(named name: String, visible: Bool) -> some View {
        if let img = StudioBackdropAssets.image(named: name) {
            GeometryReader { geo in
                let scale: CGFloat = (shouldAnimate && breathePhase && !peekArt) ? 1.024 : 1.0
                let driftY: CGFloat = (shouldAnimate && breathePhase && !peekArt) ? -5.0 : 0.0
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                    .scaleEffect(scale)
                    .offset(y: driftY)
                    .clipped()
                    .animation(
                        shouldAnimate
                            ? .easeInOut(duration: 18.0).repeatForever(autoreverses: true)
                            : .easeOut(duration: 0.4),
                        value: breathePhase
                    )
                    .animation(.easeInOut(duration: 0.35), value: peekArt)
            }
            .opacity(visible ? 1.0 : 0.0)
            .allowsHitTesting(false)
        }
    }
}
#endif

// Use the property wrapper on Command Line Tools SDKs without SwiftUI macro plugins.
private typealias BrokeshViewState<Value> = SwiftUI.State<Value>
