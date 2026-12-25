import AppKit
import StudioUI
import SwiftUI

@main
struct ShakespeareApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("Shakespeare — Script Agent") {
            ContentView()
                .environmentObject(state)
                .preferredColorScheme(state.appearance.resolvedColorScheme)
                .frame(minWidth: 1080, minHeight: 680)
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
        .defaultSize(width: 1240, height: 780)
    }
}
