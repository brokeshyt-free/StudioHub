#if os(macOS)
import AppKit
import SwiftUI

@MainActor
public enum StudioAppIconAssets {
    private static var cache: [AppWallpaper: NSImage] = [:]

    public static func resourceName(for app: AppWallpaper) -> String {
        switch app {
        case .hub: return "app-icon-hub"
        case .shakespeare: return "app-icon-shakespeare"
        case .render: return "app-icon-render"
        }
    }

    public static func url(for app: AppWallpaper) -> URL? {
        Bundle.module.url(forResource: resourceName(for: app), withExtension: "png")
    }

    public static func image(for app: AppWallpaper) -> NSImage? {
        if let cached = cache[app] { return cached }
        guard let url = url(for: app),
              let img = NSImage(contentsOf: url) else {
            return nil
        }
        cache[app] = img
        return img
    }
}

/// Renders the bespoke Retina liquid-glass macOS app icon for Studio Hub, Shakespeare, or Render.
public struct StudioAppIconView: View {
    public let app: AppWallpaper
    public let size: CGFloat

    public init(app: AppWallpaper, size: CGFloat = 44) {
        self.app = app
        self.size = size
    }

    public var body: some View {
        Group {
            if let img = StudioAppIconAssets.image(for: app) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: fallbackSymbol)
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.22)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(accessibilityTitle)
    }

    private var fallbackSymbol: String {
        switch app {
        case .hub: return "sparkles.tv"
        case .shakespeare: return "pencil.line"
        case .render: return "cube.transparent"
        }
    }

    private var accessibilityTitle: String {
        switch app {
        case .hub: return "Studio Hub Icon"
        case .shakespeare: return "Shakespeare Icon"
        case .render: return "Render Icon"
        }
    }
}
#endif
