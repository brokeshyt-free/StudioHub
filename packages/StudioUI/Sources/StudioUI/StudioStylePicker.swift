#if os(macOS)
import AppKit
import StudioContract
import SwiftUI

@MainActor
public enum StudioStyleThumbnail {
    private static var cache: [String: NSImage] = [:]

    public static func image(for styleID: String) -> NSImage? {
        if let cached = cache[styleID] { return cached }
        guard let url = Bundle.module.url(forResource: "style-thumb-\(styleID)", withExtension: "webp"),
              let img = NSImage(contentsOf: url) else {
            return nil
        }
        cache[styleID] = img
        return img
    }
}

private enum StyleFilter: Hashable {
    case favorites
    case all
    case category(StyleCategory)
}

/// Compact style selector trigger with thumbnail, pass badge, inline favorite star,
/// and a searchable, categorized 3-column thumbnail picker popover.
public struct StudioStylePicker: View {
    @Binding public var selection: String
    public let styles: [StylePack]
    public let favoriteIDs: [String]
    public let onToggleFavorite: (String) -> Void
    public let onReload: () -> Void
    public let onOpenFolder: () -> Void

    @BrokeshViewState private var isPresented: Bool = false

    public init(
        selection: Binding<String>,
        styles: [StylePack],
        favoriteIDs: [String],
        onToggleFavorite: @escaping (String) -> Void,
        onReload: @escaping () -> Void,
        onOpenFolder: @escaping () -> Void
    ) {
        self._selection = selection
        self.styles = styles
        self.favoriteIDs = favoriteIDs
        self.onToggleFavorite = onToggleFavorite
        self.onReload = onReload
        self.onOpenFolder = onOpenFolder
    }

    private var selectedPack: StylePack? {
        let lower = selection.lowercased()
        return styles.first(where: { $0.id.lowercased() == lower || $0.name.lowercased() == lower })
    }

    private var isSelectedFavorite: Bool {
        let id = selectedPack?.id ?? selection
        return favoriteIDs.contains(id)
    }

    public var body: some View {
        HStack(spacing: 4) {
            Button {
                isPresented.toggle()
            } label: {
                HStack(spacing: 8) {
                    StyleThumbView(styleID: selectedPack?.id ?? selection)
                        .frame(width: 44, height: 25)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                        )

                    VStack(alignment: .leading, spacing: 1) {
                        Text(selectedPack?.name ?? (selection.isEmpty ? "Choose Style" : selection))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        if let pack = selectedPack {
                            Text(pack.category.displayName)
                                .font(.system(size: 9))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if let pack = selectedPack {
                        PassPill(pass: pack.preferredPass)
                    }

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                StudioStylePickerPopover(
                    selection: $selection,
                    styles: styles,
                    favoriteIDs: favoriteIDs,
                    onToggleFavorite: onToggleFavorite,
                    onReload: onReload,
                    onOpenFolder: onOpenFolder,
                    dismiss: { isPresented = false }
                )
            }

            Button {
                onToggleFavorite(selectedPack?.id ?? selection)
            } label: {
                Image(systemName: isSelectedFavorite ? "star.fill" : "star")
                    .font(.system(size: 12))
                    .foregroundStyle(isSelectedFavorite ? Color.orange : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(isSelectedFavorite ? "Remove from favorites" : "Pin to favorites")
        }
    }
}

private struct StudioStylePickerPopover: View {
    @Binding var selection: String
    let styles: [StylePack]
    let favoriteIDs: [String]
    let onToggleFavorite: (String) -> Void
    let onReload: () -> Void
    let onOpenFolder: () -> Void
    let dismiss: () -> Void

    @BrokeshViewState private var searchText: String = ""
    @BrokeshViewState private var filter: StyleFilter = .all
    @BrokeshViewState private var hoveredID: String? = nil

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    private var favoriteStyles: [StylePack] {
        favoriteIDs.compactMap { id in styles.first(where: { $0.id == id }) }
    }

    private var presentCategories: [StyleCategory] {
        StyleCategory.allCases.filter { cat in styles.contains(where: { $0.category == cat }) }
    }

    private var filteredStyles: [StylePack] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base: [StylePack]
        switch filter {
        case .favorites:
            base = favoriteStyles
        case .all:
            base = styles
        case .category(let cat):
            base = styles.filter { $0.category == cat }
        }
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.name.lowercased().contains(q)
                || $0.id.lowercased().contains(q)
                || $0.tagline.lowercased().contains(q)
                || $0.category.displayName.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                TextField("Search \(styles.count) styles (e.g. stickman, anime, noir)…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .padding(3)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip(title: "★ Favorites (\(favoriteStyles.count))", target: .favorites)
                    filterChip(title: "All (\(styles.count))", target: .all)
                    ForEach(presentCategories, id: \.self) { cat in
                        filterChip(title: cat.displayName, target: .category(cat))
                    }
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if filter == .all && searchText.trimmingCharacters(in: .whitespaces).isEmpty && !favoriteStyles.isEmpty {
                        Text("Favorites")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(favoriteStyles) { pack in
                                styleCard(pack)
                            }
                        }
                        Divider().opacity(0.5)
                        Text("All Styles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                    }

                    if filteredStyles.isEmpty {
                        Text(filter == .favorites ? "No favorite styles yet. Click ☆ on any style to pin it here." : "No matching styles.")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 28)
                    } else {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(filteredStyles) { pack in
                                styleCard(pack)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
                .animation(.snappy(duration: 0.2), value: filter)
                .animation(.snappy(duration: 0.2), value: searchText)
            }

            Divider().opacity(0.5)

            HStack {
                Button {
                    onOpenFolder()
                } label: {
                    Label("Open Styles Folder", systemImage: "folder")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    onReload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Reload custom .json styles")

                Spacer()

                Text("Drop style.v1.json or sdxl_prompt_styler .json")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(12)
        .frame(width: 560, height: 470)
    }

    private func filterChip(title: String, target: StyleFilter) -> some View {
        let active = (filter == target)
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                filter = target
            }
        } label: {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(active ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.08), in: Capsule())
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func styleCard(_ pack: StylePack) -> some View {
        let isSelected = (selection.lowercased() == pack.id.lowercased())
        let isFav = favoriteIDs.contains(pack.id)
        let isHovered = (hoveredID == pack.id)
        let cardShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        return ZStack(alignment: .topTrailing) {
            Button {
                selection = pack.id
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    StyleThumbView(styleID: pack.id)
                        .aspectRatio(16.0 / 9.0, contentMode: .fill)
                        .frame(maxWidth: .infinity)
                        .clipped()

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(pack.name)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            PassPill(pass: pack.preferredPass)
                        }
                        Text(pack.tagline.isEmpty ? pack.category.displayName : pack.tagline)
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .background(Color.primary.opacity(isHovered ? 0.09 : 0.05), in: cardShape)
                .clipShape(cardShape)
                .overlay(
                    cardShape
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(isHovered ? 0.32 : 0.14),
                            lineWidth: isSelected ? 2 : (isHovered ? 1.1 : 0.75)
                        )
                )
                .contentShape(cardShape)
            }
            .buttonStyle(.plain)

            Button {
                onToggleFavorite(pack.id)
            } label: {
                Image(systemName: isFav ? "star.fill" : "star")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isFav ? Color.yellow : Color.white.opacity(0.88))
                    .symbolEffect(.bounce, value: isFav)
                    .padding(5)
                    .background(Color.black.opacity(0.55), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(5)
            .help(isFav ? "Unfavorite" : "Favorite")
        }
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(.snappy(duration: 0.16), value: isHovered)
        .onHover { inside in
            hoveredID = inside ? pack.id : (hoveredID == pack.id ? nil : hoveredID)
        }
    }
}

private struct StyleThumbView: View {
    let styleID: String

    var body: some View {
        if let img = StudioStyleThumbnail.image(for: styleID) {
            Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color.accentColor.opacity(0.32), Color.primary.opacity(0.12)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "paintbrush.pointed")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
    }
}

private struct PassPill: View {
    let pass: StylePass

    var body: some View {
        Text(pass.badgeLabel)
            .font(.system(size: 8.5, weight: .bold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1.5)
            .background(
                pass == .depth ? Color.blue.opacity(0.18) : Color.purple.opacity(0.20),
                in: RoundedRectangle(cornerRadius: 3, style: .continuous)
            )
            .foregroundStyle(pass == .depth ? Color.blue : Color.purple)
    }
}
#endif

// Use the property wrapper on Command Line Tools SDKs without SwiftUI macro plugins.
private typealias BrokeshViewState<Value> = SwiftUI.State<Value>
