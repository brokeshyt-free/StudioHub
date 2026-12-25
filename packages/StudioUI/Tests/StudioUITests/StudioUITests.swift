#if os(macOS)
import AppKit
import StudioContract
import StudioUI
import SwiftUI
import XCTest

@MainActor
final class StudioUITests: XCTestCase {
    private func pixelDimensions(of image: NSImage) -> (width: Int, height: Int)? {
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return (cg.width, cg.height)
        }
        return nil
    }

    func testAll30BuiltInStyleThumbnailsLoadWithExpectedDimensions() throws {
        XCTAssertEqual(StudioStyleCatalog.builtIn.count, 30)
        for style in StudioStyleCatalog.builtIn {
            let img = try XCTUnwrap(
                StudioStyleThumbnail.image(for: style.id),
                "Missing bundled style thumbnail for \(style.id)"
            )
            let dims = try XCTUnwrap(pixelDimensions(of: img), "Could not read pixel dimensions for \(style.id)")
            XCTAssertEqual(dims.width, 256, "Expected 256px width for \(style.id)")
            XCTAssertEqual(dims.height, 144, "Expected 144px height for \(style.id)")
        }
        XCTAssertNil(StudioStyleThumbnail.image(for: "nonexistent_style_xyz"))
    }

    func testBackdropsExistAtExact4KUHDResolution() throws {
        for (label, name) in [("Dark", "backdrop"), ("Light", "backdrop-light")] {
            let url = try XCTUnwrap(
                StudioBackdropAssets.url(named: name),
                "Missing bundled 4K \(name).jpg in StudioUI resources"
            )
            let img = try XCTUnwrap(
                StudioBackdropAssets.image(named: name),
                "Failed to decode \(label) backdrop at \(url.path)"
            )
            let dims = try XCTUnwrap(pixelDimensions(of: img), "Could not read pixel dims for \(label) backdrop")
            XCTAssertEqual(dims.width, 3840, "\(label) backdrop width must be exact 4K UHD (3840px)")
            XCTAssertEqual(dims.height, 2160, "\(label) backdrop height must be exact 4K UHD (2160px)")
        }
    }

    func testAppearanceAndViewsInstantiateCleanly() {
        XCTAssertNil(StudioAppearance.system.resolvedColorScheme)
        XCTAssertEqual(StudioAppearance.light.resolvedColorScheme, .light)
        XCTAssertEqual(StudioAppearance.dark.resolvedColorScheme, .dark)

        XCTAssertNil(StudioAppearance.system.nsAppearance)
        XCTAssertEqual(StudioAppearance.light.nsAppearance?.name, .aqua)
        XCTAssertEqual(StudioAppearance.dark.nsAppearance?.name, .darkAqua)
        applyStudioAppearance(.light)
        applyStudioAppearance(.dark)
        applyStudioAppearance(.system)

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            XCTAssertNotNil(StudioAdaptiveColors.success(for: scheme))
            XCTAssertNotNil(StudioAdaptiveColors.warning(for: scheme))
            XCTAssertNotNil(StudioAdaptiveColors.error(for: scheme))
            XCTAssertNotNil(StudioAdaptiveColors.subSurface(for: scheme))
            XCTAssertNotNil(StudioAdaptiveColors.subBorder(for: scheme))
            XCTAssertNotNil(StudioAdaptiveColors.fieldSurface(for: scheme))
            XCTAssertNotNil(StudioAdaptiveColors.pillMutedBg(for: scheme))
        }

        XCTAssertEqual(AppWallpaper.allCases.count, 3)
        for wp in AppWallpaper.allCases {
            XCTAssertFalse(wp.label.isEmpty)
            let view = StudioBackdropView(app: wp, isPaused: false, peekArt: false)
            XCTAssertNotNil(view.body)
        }

        var selected = "gritty_documentary_35mm"
        let picker = StudioStylePicker(
            selection: Binding(get: { selected }, set: { selected = $0 }),
            styles: StudioStyleCatalog.builtIn,
            favoriteIDs: StudioSettings.defaultFavoriteStyles,
            onToggleFavorite: { _ in },
            onReload: {},
            onOpenFolder: {}
        )
        XCTAssertNotNil(picker.body)

        var appearance: StudioAppearance = .dark
        let toggle = StudioThemeToggle(appearance: Binding(get: { appearance }, set: { appearance = $0 }))
        XCTAssertNotNil(toggle.body)

        for tint in GlassTint.allCases {
            let styled = Text("Glass").studioGlass(tint: tint, cornerRadius: 16)
            XCTAssertNotNil(styled)
        }
    }

    func testAll3AppIconsLoadAtRetinaResolution() throws {
        for app in AppWallpaper.allCases {
            let url = try XCTUnwrap(
                StudioAppIconAssets.url(for: app),
                "Missing bundled PNG app icon for \(app.rawValue)"
            )
            let img = try XCTUnwrap(
                StudioAppIconAssets.image(for: app),
                "Failed to decode PNG app icon at \(url.path)"
            )
            let dims = try XCTUnwrap(pixelDimensions(of: img), "Could not read pixel dims for \(app.rawValue) icon")
            XCTAssertEqual(dims.width, 256, "\(app.rawValue) icon width must be 256px")
            XCTAssertEqual(dims.height, 256, "\(app.rawValue) icon height must be 256px")

            let iconView = StudioAppIconView(app: app, size: 46)
            XCTAssertNotNil(iconView.body)
        }
    }
}
#endif
