import StudioContract
import StudioUI
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var state: HubState
    @Environment(\.colorScheme) private var colorScheme
    @BrokeshViewState private var hoveredTab: HubTab?

    var body: some View {
        ZStack {
            StudioBackdropView(
                app: .hub,
                isPaused: state.isBackdropPaused,
                peekArt: state.peekArt
            )

            if state.peekArt {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.28)) { state.peekArt = false }
                    }
            }

            VStack(spacing: 14) {
                // Sit cleanly below macOS's 28pt hidden-titlebar drag strip so header buttons
                // never lose clicks to the window titlebar drag region.
                headerDock
                    .padding(.top, 30)

                // Left-biased workspace so the crowned figure shines cleanly in full 4K.
                GeometryReader { geo in
                    let contentWidth = min(max(geo.size.width * 0.68, 720), 960)
                    HStack(alignment: .top, spacing: 0) {
                        ScrollView {
                            tabBody
                                .id(state.activeTab)
                                .transition(.opacity.combined(with: .offset(y: 4)))
                                .padding(.bottom, 32)
                        }
                        .scrollIndicators(.hidden)
                        .frame(width: min(contentWidth, geo.size.width), alignment: .leading)
                        .animation(.easeOut(duration: 0.16), value: state.activeTab)

                        Spacer(minLength: 0)
                    }
                }
                .opacity(state.peekArt ? 0.0 : 1.0)
                .allowsHitTesting(!state.peekArt)
                .animation(.easeInOut(duration: 0.28), value: state.peekArt)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 14)
            .animation(.easeInOut(duration: 0.22), value: state.settings.glassTint)
        }
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(state.isBackdropPaused ? StudioAdaptiveColors.warning(for: colorScheme) : StudioAdaptiveColors.success(for: colorScheme))
                        .frame(width: 6, height: 6)
                    let mode = colorScheme == .light ? "Light" : "Dark"
                    Text("\(AppWallpaper.hub.label) \(mode)\(state.isBackdropPaused ? " (paused)" : "")")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .studioGlass(tint: state.settings.glassTint, cornerRadius: 10)
                .allowsHitTesting(false)

                if let banner = state.statusBanner {
                    HStack(spacing: 6) {
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Button {
                            withAnimation(.easeOut(duration: 0.2)) { state.statusBanner = nil }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(3)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .studioGlass(tint: .smoke, cornerRadius: 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .animation(.snappy(duration: 0.22), value: state.statusBanner)
        }
        .onKeyPress(.escape) {
            if state.peekArt {
                withAnimation(.easeInOut(duration: 0.28)) { state.peekArt = false }
                return .handled
            }
            return .ignored
        }
    }

    private var headerDock: some View {
        let isLight = colorScheme == .light
        return HStack(spacing: 10) {
            StudioAppIconView(app: .hub, size: 24)
                .help("Studio Hub")

            // Left: Hub tabs with full-pill contentShape hit targets
            HStack(spacing: 3) {
                ForEach(HubTab.allCases) { tab in
                    let active = state.activeTab == tab
                    let hovered = hoveredTab == tab
                    let pillShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            state.activeTab = tab
                            if state.peekArt { state.peekArt = false }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11, weight: .semibold))
                            Text(tab.title)
                                .font(.system(size: 12, weight: active ? .semibold : .medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            active
                                ? AnyShapeStyle(Color.accentColor.opacity(isLight ? 0.20 : 0.28))
                                : (hovered
                                    ? AnyShapeStyle(Color.primary.opacity(isLight ? 0.08 : 0.10))
                                    : AnyShapeStyle(Color.clear)),
                            in: pillShape
                        )
                        .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.84))
                        .contentShape(pillShape)
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        hoveredTab = inside ? tab : (hoveredTab == tab ? nil : hoveredTab)
                    }
                }
            }

            Spacer(minLength: 6)

            // Right: Local/Hybrid/Cloud switcher, GPU lease pill, Light/Dark toggle, Peek Art
            HStack(spacing: 6) {
                presetSwitcher

                leasePill

                StudioThemeToggle(appearance: $state.settings.appearance) { next in
                    applyStudioAppearance(next)
                    state.persistSettings()
                }

                let peekShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                Button {
                    withAnimation(.easeInOut(duration: 0.28)) {
                        state.peekArt.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: state.peekArt ? "eye.slash" : "eye")
                            .font(.system(size: 11, weight: .semibold))
                        Text(state.peekArt ? "Show UI" : "Peek Art")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(
                        StudioAdaptiveColors.subSurface(for: colorScheme),
                        in: peekShape
                    )
                    .overlay(
                        peekShape.strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.85)
                    )
                    .foregroundStyle(Color.primary)
                    .contentShape(peekShape)
                }
                .buttonStyle(.plain)
                .help(state.peekArt ? "Show controls (or press Esc)" : "Hide UI to view 4K artwork")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .studioGlass(tint: state.settings.glassTint, cornerRadius: 16)
    }

    private var presetSwitcher: some View {
        let isLight = colorScheme == .light
        return HStack(spacing: 2) {
            ForEach(ExecutionPreset.allCases) { preset in
                let active = state.settings.effectivePreset == preset
                let pillShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                Button {
                    state.applyPreset(preset)
                } label: {
                    Text(preset.displayName)
                        .font(.system(size: 11, weight: active ? .semibold : .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            active ? AnyShapeStyle(Color.accentColor.opacity(isLight ? 0.20 : 0.28)) : AnyShapeStyle(Color.clear),
                            in: pillShape
                        )
                        .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.82))
                        .contentShape(pillShape)
                }
                .buttonStyle(.plain)
                .help(preset == .hybrid ? "Hybrid: Cloud Script + Local Texture + Cloud Video" : "\(preset.displayName) mode")
            }
        }
        .padding(3)
        .background(
            StudioAdaptiveColors.subSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.85)
        )
    }

    private var leasePill: some View {
        let isFullCloud = (state.activeLease == nil && state.settings.effectivePreset == .cloud)
        return HStack(spacing: 6) {
            Circle()
                .fill(isFullCloud ? Color.accentColor : (state.activeLease == nil ? StudioAdaptiveColors.success(for: colorScheme) : StudioAdaptiveColors.warning(for: colorScheme)))
                .frame(width: 7, height: 7)
            if let lease = state.activeLease {
                Text("\(lease.owner.rawValue) · \(Int(lease.memoryCapGB)) GB")
                    .font(.caption.monospacedDigit())
            } else if isFullCloud {
                Text("Cloud · 0 GB GPU")
                    .font(.caption.monospacedDigit())
            } else {
                Text("Idle · 0 / \(state.settings.ramCapGB) GB")
                    .font(.caption.monospacedDigit())
            }
        }
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            StudioAdaptiveColors.subSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(StudioAdaptiveColors.subBorder(for: colorScheme), lineWidth: 0.85)
        )
    }

    @ViewBuilder
    private var tabBody: some View {
        switch state.activeTab {
        case .create:
            CreateTabView()
        case .apps:
            AppsTabView()
        case .models:
            ModelsTabView()
        case .test:
            TestTabView()
        case .settings:
            SettingsTabView()
        case .keys:
            KeysTabView()
        }
    }
}

// Use the property wrapper on Command Line Tools SDKs without SwiftUI macro plugins.
private typealias BrokeshViewState<Value> = SwiftUI.State<Value>
