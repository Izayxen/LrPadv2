//
//  FilmstripView.swift
//  LrPad — Phase 6
//
//  Horizontal filmstrip plus the thumbnail cell shared with the Library grid.
//  Previews are the files' embedded JPEGs, read off the main actor. They show the
//  camera rendering, not the current edit.
//

import SwiftUI
import CoreGraphics

// MARK: - Filmstrip

struct FilmstripView: View {
    let library: LibraryStore

    private let thumbnailSize: CGFloat = 104

    var body: some View {
        let assets = library.visibleAssets

        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 4) {
                    ForEach(assets) { asset in
                        ThumbnailView(asset: asset, library: library, size: thumbnailSize)
                            .onTapGesture { library.select(asset.id) }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onAppear { scroll(proxy, to: library.selectedID, animated: false) }
            .onChange(of: library.selectedID) { _, id in
                scroll(proxy, to: id, animated: true)
            }
            .onChange(of: library.visibleIDs) { _, _ in
                scroll(proxy, to: library.selectedID, animated: false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LrCTheme.panel)
        .overlay {
            if assets.isEmpty {
                Text(library.assets.isEmpty ? "Add a folder to see photos here" : "No photos match this filter")
                    .font(LrCTheme.font(11))
                    .foregroundStyle(LrCTheme.textSecondary)
            }
        }
        .overlay(alignment: .top) {
            Rectangle().fill(LrCTheme.border).frame(height: 1)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: UUID?, animated: Bool) {
        guard let id else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }
}

// MARK: - Thumbnail cell

struct ThumbnailView: View {
    let asset: PhotoAsset
    let library: LibraryStore
    let size: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var didFail = false

    private let footerHeight: CGFloat = 18

    private var isSelected: Bool { library.selectedID == asset.id }

    var body: some View {
        VStack(spacing: 0) {
            preview
                .frame(width: size, height: size - footerHeight)
                .overlay(alignment: .topLeading) { flagBadge }
                .overlay(alignment: .topTrailing) { labelDot }
                .overlay(alignment: .bottomTrailing) { editedBadge }
            stars
                .frame(width: size, height: footerHeight)
        }
        .background(isSelected ? LrCTheme.chipSelected : LrCTheme.header)
        .overlay {
            Rectangle()
                .strokeBorder(isSelected ? LrCTheme.accent : LrCTheme.border,
                              lineWidth: isSelected ? 2 : 1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .task(id: asset.id) { await loadPreview() }
    }

    // MARK: Pieces

    @ViewBuilder
    private var preview: some View {
        if let image {
            Image(decorative: image, scale: displayScale)
                .resizable()
                .scaledToFit()
                .padding(4)
                .opacity(asset.pickFlag == .rejected ? 0.4 : 1)
        } else {
            VStack(spacing: 4) {
                Image(systemName: didFail ? "exclamationmark.triangle" : "photo")
                    .font(.system(size: 18))
                Text(asset.fileName)
                    .font(LrCTheme.font(9))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 4)
            }
            .foregroundStyle(LrCTheme.textDisabled)
        }
    }

    @ViewBuilder
    private var flagBadge: some View {
        switch asset.pickFlag {
        case .picked:
            badge("flag.fill", color: LrCTheme.flagPick)
        case .rejected:
            badge("xmark.circle.fill", color: LrCTheme.flagReject)
        case .unflagged:
            EmptyView()
        }
    }

    @ViewBuilder
    private var labelDot: some View {
        if let hex = asset.colorLabel.hex {
            Circle()
                .fill(Color(hex: hex))
                .overlay(Circle().stroke(LrCTheme.border, lineWidth: 1))
                .frame(width: 10, height: 10)
                .padding(5)
        }
    }

    @ViewBuilder
    private var editedBadge: some View {
        if asset.hasEdits {
            badge("slider.horizontal.3", color: LrCTheme.textPrimary)
        }
    }

    private func badge(_ symbol: String, color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(color)
            .padding(3)
            .background(LrCTheme.infoOverlay, in: RoundedRectangle(cornerRadius: 2))
            .padding(3)
    }

    private var stars: some View {
        HStack(spacing: 1) {
            if asset.rating > 0 {
                ForEach(1...5, id: \.self) { value in
                    Image(systemName: "star.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(value <= asset.rating ? LrCTheme.starFilled : LrCTheme.starEmpty)
                }
            }
        }
    }

    private var accessibilityText: String {
        var parts = [asset.fileName]
        if asset.rating > 0 { parts.append("\(asset.rating) stars") }
        if asset.pickFlag == .picked { parts.append("picked") }
        if asset.pickFlag == .rejected { parts.append("rejected") }
        if asset.colorLabel != .unlabeled { parts.append("\(asset.colorLabel) label") }
        if asset.hasEdits { parts.append("edited") }
        return parts.joined(separator: ", ")
    }

    // MARK: Loading

    private func loadPreview() async {
        guard image == nil, let folder = library.folder(for: asset) else { return }
        didFail = false

        // Capture only Sendable values; the MainActor store stays on this side.
        let engine = library.engine
        let asset = asset
        let pixels = Int((size * max(displayScale, 1)).rounded(.up))

        let task = Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            return try? engine.embeddedPreview(for: asset, in: folder, maxPixelSize: pixels)
        }
        let loaded = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        guard !Task.isCancelled else { return }
        image = loaded
        didFail = loaded == nil
    }
}
