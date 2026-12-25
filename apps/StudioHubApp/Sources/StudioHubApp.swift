import AppKit
import StudioContract
import StudioUI
import SwiftUI

@main
struct StudioHubApp: App {
    @StateObject private var state = HubState()

    var body: some Scene {
        WindowGroup("Studio Hub") {
            ContentView()
                .environmentObject(state)
                .preferredColorScheme(state.settings.appearance.resolvedColorScheme)
                .frame(minWidth: 1160, minHeight: 720)
                .onAppear {
                    applyStudioAppearance(state.settings.appearance)
                }
                .onChange(of: state.settings.appearance) { _, next in
                    applyStudioAppearance(next)
                }
                .onOpenURL { url in
                    state.handleIncomingURL(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 820)
    }
}
