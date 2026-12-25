import AppKit
import StudioUI
import SwiftUI

@main
struct RenderApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("Render — Video Agent") {
            ContentView()
                .environmentObject(state)
                .preferredColorScheme(state.appearance.resolvedColorScheme)
                .frame(minWidth: 980, minHeight: 640)
                .onAppear {
                    applyStudioAppearance(state.appearance)
                }
                .onChange(of: state.appearance) { _, next in
                    applyStudioAppearance(next)
                }
                .onOpenURL { url in
                    state.handleIncomingURL(url)
                }
        }
        .defaultSize(width: 1160, height: 740)
    }
}
