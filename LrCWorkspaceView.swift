//
//  LrCWorkspaceView.swift
//  LrPad — Phase 5
//
//  The Lightroom Classic-style shell.
//    • Module bar: Library (G) | Develop (D), panel toggles, Export (⌘⇧E)
//    • Left: Navigator (preview + Fit / 100% / 200%), Folders, Presets
//    • Centre: Library grid, or the Develop loupe with crop overlay
//    • Right (Develop): histogram + readout, tool strip, crop controls, adjustment panels
//    • Bottom: filmstrip
//  Keyboard: 0–5 rating, P/X/U flags, 6–9 colour labels, ←/→ navigate,
//  \ before/after, I info overlay, R crop, ⌘⇧E export.
//
//  `LibraryStore` owns the catalog, sidecars, decoding and denoising. Every edit goes
//  through it: it updates the in-memory asset, refreshes the index and queues a
//  debounced sidecar save.
//

import SwiftUI
import UniformTypeIdentifiers
import CoreGraphics

// MARK: - Module & filter enums

enum WorkspaceModule: String, CaseIterable, Sendable {
    case library = "Library"
    case develop = "Develop"
}

enum ToolMode: Sendable, Equatable {
    case none
    case crop
}

enum LibraryFilterChip: String, CaseIterable, Sendable {
    case all = "All"
    case picks = "Picks"
    case rejects = "Rejects"
    case edited = "Edited"
}

// MARK: - Store

@MainActor
@Observable
final class LibraryStore {

    // Services
    let catalog: CatalogIndex
    let sidecar: SidecarManager
    let engine: RAWDecodeEngine
    let denoiser: AIDenoiseEngine

    // Catalog state
    private(set) var folders: [CatalogFolder] = []
    private(set) var assets: [PhotoAsset] = []
    private(set) var visibleIDs: [UUID] = []

    // Develop state
    private(set) var session: (any RAWDecodeSession)?
    private(set) var previewImage: CGImage?
    private(set) var isDenoising = false
    private(set) var isImporting = false
    var statusMessage: String?

    // Selection & UI state
    private(set) var selectedID: UUID?
    var module: WorkspaceModule = .library
    var tool: ToolMode = .none
    var viewState = LoupeViewState()
    var compare: CompareMode = .off
    var showsInfo = true

    var filterChip: LibraryFilterChip = .all {
        didSet { refreshVisible() }
    }
    var folderFilter: UUID? {
        didSet { refreshVisible() }
    }

    /// As-shot white balance per asset, remembered so denoised stacks match the RAW.
    private var asShotCache: [UUID: AsShotWhiteBalance] = [:]
    private var unavailableFolders: [CatalogFolder] = []
    private var didRestore = false
    private var previewTask: Task<Void, Never>?
    private var indexTask: Task<Void, Never>?
    private var pendingIndexIDs: Set<UUID> = []

    init(catalog: CatalogIndex,
         sidecar: SidecarManager,
         engine: RAWDecodeEngine,
         denoiser: AIDenoiseEngine) {
        self.catalog = catalog
        self.sidecar = sidecar
        self.engine = engine
        self.denoiser = denoiser
    }

    // MARK: Derived state

    var selectedAsset: PhotoAsset? {
        guard let selectedID else { return nil }
        return assets.first { $0.id == selectedID }
    }

    var currentEdit: EditState {
        selectedAsset?.editState ?? EditState()
    }

    var visibleAssets: [PhotoAsset] {
        let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        return visibleIDs.compactMap { byID[$0] }
    }

    var editBinding: Binding<EditState> {
        Binding(get: { self.currentEdit }, set: { self.setEdit($0) })
    }

    var cropBinding: Binding<CropSettings> {
        Binding(
            get: { self.currentEdit.crop },
            set: { crop in
                var edit = self.currentEdit
                edit.crop = crop
                self.setEdit(edit)
            }
        )
    }

    func folder(for asset: PhotoAsset) -> CatalogFolder? {
        folders.first { $0.id == asset.folderID }
    }

    private var filter: PhotoFilter {
        var filter = PhotoFilter()
        filter.folderID = folderFilter
        switch filterChip {
        case .all: break
        case .picks: filter.pickFlag = .picked
        case .rejects: filter.pickFlag = .rejected
        case .edited: filter.editedOnly = true
        }
        return filter
    }

    private func refreshVisible() {
        visibleIDs = (try? catalog.matchingAssetIDs(filter)) ?? assets.map(\.id)
    }

    // MARK: Import

    func addFolder(_ url: URL) async {
        isImporting = true
        defer { isImporting = false }

        if folders.contains(where: { $0.refers(to: url) }) {
            statusMessage = "\(url.lastPathComponent) is already in the catalog"
            return
        }

        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }

        do {
            let bookmark = try CatalogFolder.makeBookmark(for: url)
            let folder = CatalogFolder(name: url.lastPathComponent,
                                       parentID: nil,
                                       bookmarkData: bookmark,
                                       isExternal: false,
                                       imageCount: 0)
            let scanned = try await FolderScanner.scan(folder: folder)
            let report = try await sidecar.loadAll(for: scanned, in: folder)
            let merged = report.applied(to: scanned)

            var stored = folder
            stored.imageCount = merged.count
            folders.append(stored)
            persistFolders()
            assets.append(contentsOf: merged)
            try catalog.rebuild(from: assets)
            refreshVisible()

            var message = "Added \(merged.count) photos from \(folder.name)"
            if !report.failures.isEmpty {
                message += " (\(report.failures.count) sidecars unreadable)"
            }
            statusMessage = message
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    // MARK: Selection & sessions

    func select(_ id: UUID?) {
        guard id != selectedID else { return }
        selectedID = id
        viewState = LoupeViewState()
        compare = .off
        tool = .none
        previewImage = nil
        loadPreview()
        Task { await loadSession() }
    }

    private func loadPreview() {
        previewTask?.cancel()
        guard let asset = selectedAsset, let folder = folder(for: asset) else {
            previewImage = nil
            return
        }
        let engine = self.engine
        let token = asset.id
        previewTask = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                try? engine.embeddedPreview(for: asset, in: folder, maxPixelSize: 720)
            }.value
            guard !Task.isCancelled, let self, self.selectedID == token else { return }
            self.previewImage = image
        }
    }

    /// Opens the RAW session, or the denoised stack when one is recorded.
    /// Stale loads (the selection moved on) are discarded.
    func loadSession() async {
        guard let asset = selectedAsset, let folder = folder(for: asset) else {
            session = nil
            return
        }
        let token = asset.id
        do {
            let opened: any RAWDecodeSession
            if let record = asset.editState.detail.aiDenoise, record.outputFileName != nil {
                opened = try denoiser.loadStack(
                    for: asset,
                    record: record,
                    in: folder,
                    asShot: asShotCache[asset.id] ?? AsShotWhiteBalance(temperature: 5500, tint: 0))
            } else {
                opened = try await engine.openSessionAsync(for: asset, in: folder)
                asShotCache[asset.id] = opened.asShotWhiteBalance
            }
            guard token == selectedID else { return }
            session = opened
            statusMessage = nil
        } catch {
            guard token == selectedID else { return }
            session = nil
            statusMessage = error.localizedDescription
        }
    }

    // MARK: Editing

    private func mutate(_ id: UUID, _ change: (inout PhotoAsset) -> Void) {
        guard let index = assets.firstIndex(where: { $0.id == id }) else { return }
        change(&assets[index])
        let asset = assets[index]
        scheduleIndexUpdate(asset.id)
        if let folder = folder(for: asset) {
            Task { await sidecar.scheduleSave(asset, in: folder) }
        }
    }

    private func mutateSelected(_ change: (inout PhotoAsset) -> Void) {
        guard let selectedID else { return }
        mutate(selectedID, change)
    }

    func setEdit(_ edit: EditState) {
        mutateSelected { $0.editState = edit }
    }

    func applyPreset(_ preset: EditPreset) {
        mutateSelected { $0.editState = preset.applied(to: $0.editState) }
    }

    func resetAdjustments() async {
        if let record = selectedAsset?.editState.detail.aiDenoise {
            await removeAIDenoise(record: record)
        }
        mutateSelected { $0.editState = EditState() }
        await loadSession()
    }

    // MARK: Ratings, flags, labels

    func setRating(_ value: Int) {
        mutateSelected { asset in
            asset.rating = (asset.rating == value && value > 0) ? 0 : value
        }
    }

    func setFlag(_ flag: PickFlag) {
        mutateSelected { $0.pickFlag = flag }
    }

    func setLabel(_ label: ColorLabel) {
        mutateSelected { asset in
            asset.colorLabel = (asset.colorLabel == label && label != .unlabeled) ? .unlabeled : label
        }
    }

    // MARK: Navigation

    func step(_ delta: Int) {
        guard !visibleIDs.isEmpty else { return }
        let current = selectedID.flatMap { visibleIDs.firstIndex(of: $0) } ?? 0
        let next = min(max(current + delta, 0), visibleIDs.count - 1)
        select(visibleIDs[next])
    }

    // MARK: AI denoise

    func runAIDenoise(amount: Double = 100) async {
        guard let asset = selectedAsset, let folder = folder(for: asset) else { return }
        isDenoising = true
        defer { isDenoising = false }
        do {
            // Always denoise from the RAW, even when a stack is already showing.
            let raw = try await engine.openSessionAsync(for: asset, in: folder)
            asShotCache[asset.id] = raw.asShotWhiteBalance
            let record = try await denoiser.denoise(asset: asset, in: folder,
                                                    session: raw, amount: amount, progress: nil)
            mutate(asset.id) { $0.editState.detail.aiDenoise = record }
            guard selectedID == asset.id else { return }
            session = try denoiser.loadStack(for: asset, record: record, in: folder,
                                             asShot: raw.asShotWhiteBalance)
            statusMessage = "AI denoise applied (\(record.modelIdentifier))"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func removeAIDenoise() async {
        guard let record = selectedAsset?.editState.detail.aiDenoise else { return }
        await removeAIDenoise(record: record)
        await loadSession()
    }

    private func removeAIDenoise(record: AIDenoiseRecord) async {
        guard let asset = selectedAsset, let folder = folder(for: asset) else { return }
        try? denoiser.deleteStack(for: asset, record: record, in: folder)
        mutate(asset.id) { $0.editState.detail.aiDenoise = nil }
    }

    // MARK: Restore & folder persistence

    func restoreFolders() async {
        guard !didRestore else { return }
        didRestore = true
        let saved = LibraryPersistence.loadFolders()
        guard !saved.isEmpty else { return }
        isImporting = true
        defer { isImporting = false }

        var restored: [CatalogFolder] = []
        var merged: [PhotoAsset] = []
        var problems: [String] = []
        var unavailable: [CatalogFolder] = []
        for folder in saved {
            do {
                let scanned = try await FolderScanner.scan(folder: folder)
                let report = try await sidecar.loadAll(for: scanned, in: folder)
                var kept = folder
                kept.imageCount = scanned.count
                restored.append(kept)
                merged.append(contentsOf: report.applied(to: scanned))
                if !report.failures.isEmpty {
                    problems.append("\(folder.name): \(report.failures.count) unreadable sidecars")
                }
            } catch {
                unavailable.append(folder)
                problems.append("\(folder.name): \(error.localizedDescription)")
            }
        }
        folders = restored
        unavailableFolders = unavailable
        assets = merged
        do { try catalog.rebuild(from: assets) }
        catch { problems.append("catalog: \(error.localizedDescription)") }
        refreshVisible()
        persistFolders()
        if !problems.isEmpty {
            statusMessage = "Some folders could not be reopened (" + problems.joined(separator: "; ") + ")"
        }
    }

    private func persistFolders() {
        do { try LibraryPersistence.saveFolders(folders + unavailableFolders) }
        catch { statusMessage = "Could not save folder list: \(error.localizedDescription)" }
    }

    private func scheduleIndexUpdate(_ id: UUID) {
        pendingIndexIDs.insert(id)
        indexTask?.cancel()
        indexTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.flushIndex()
        }
    }

    private func flushIndex() {
        let ids = pendingIndexIDs
        pendingIndexIDs.removeAll()
        for asset in assets where ids.contains(asset.id) {
            try? catalog.upsert(asset)
        }
        refreshVisible()
    }

    // MARK: Persistence

    func flushSidecars() async {
        indexTask?.cancel()
        flushIndex()
        await sidecar.flush()
    }
}

// MARK: - Workspace view

struct LrCWorkspaceView: View {
    let library: LibraryStore

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    @State private var monitor = HistogramMonitor()
    @State private var renderer: DevelopRenderer?

    @State private var showsLeft = true
    @State private var showsRight = true
    @State private var showsFilmstrip = true
    @State private var showsExport = false
    @State private var showsImporter = false

    @State private var navExpanded = true
    @State private var foldersExpanded = true
    @State private var presetsExpanded = true

    var body: some View {
        VStack(spacing: 0) {
            moduleBar

            HStack(spacing: 0) {
                if showsLeft {
                    leftPanel.frame(width: 236)
                }
                centre.frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsRight && library.module == .develop {
                    rightPanel.frame(width: 300)
                }
            }

            if showsFilmstrip {
                FilmstripView(library: library)
                    .frame(height: 116)
            }

            statusBar
        }
        .background(LrCTheme.canvas)
        .foregroundStyle(LrCTheme.textPrimary)
        .background(shortcuts)
        .fileImporter(isPresented: $showsImporter,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await library.addFolder(url) }
            }
        }
        .sheet(isPresented: $showsExport) {
            ExportSheetView(library: library)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                Task { await library.flushSidecars() }
            }
        }
        .onChange(of: library.module) { _, module in
            if module == .library { library.tool = .none }
        }
        .task { await library.restoreFolders() }
    }

    // MARK: Module bar

    private var moduleBar: some View {
        HStack(spacing: 8) {
            Text("LrPad")
                .font(LrCTheme.font(12, weight: .semibold))
            Text(catalogSummary)
                .font(LrCTheme.font(11))
                .foregroundStyle(LrCTheme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 12)

            LrCChip(title: "", systemImage: "sidebar.left", isOn: showsLeft) { showsLeft.toggle() }
            LrCChip(title: "", systemImage: "sidebar.right", isOn: showsRight) { showsRight.toggle() }
            LrCChip(title: "", systemImage: "rectangle.bottomthird.inset.filled", isOn: showsFilmstrip) {
                showsFilmstrip.toggle()
            }

            LrCChip(title: "Library", isOn: library.module == .library, shortcut: "g") {
                library.module = .library
            }
            LrCChip(title: "Develop", isOn: library.module == .develop, shortcut: "d") {
                library.module = .develop
            }
            LrCChip(title: "Export", isOn: false) { showsExport = true }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(LrCTheme.header)
        .overlay(alignment: .bottom) {
            Rectangle().fill(LrCTheme.border).frame(height: 1)
        }
    }

    private var catalogSummary: String {
        let total = library.assets.count
        let shown = library.visibleIDs.count
        let imports = library.isImporting ? " · importing…" : ""
        return "\(total) photos · \(shown) shown\(imports)"
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            if library.isDenoising {
                ProgressView().controlSize(.small)
                Text("AI denoising…")
            }
            Text(library.statusMessage ?? "")
                .lineLimit(1)
            Spacer()
        }
        .font(LrCTheme.font(10))
        .foregroundStyle(LrCTheme.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: 20)
        .background(LrCTheme.header)
    }

    // MARK: Left panel

    private var leftPanel: some View {
        LrCPanel {
            ScrollView {
                VStack(spacing: 0) {
                    LrCSectionHeader(title: "Navigator", isExpanded: $navExpanded)
                    if navExpanded {
                        navigator.padding(8)
                    }
                    LrCSectionHeader(title: "Folders", isExpanded: $foldersExpanded)
                    if foldersExpanded {
                        foldersList.padding(.vertical, 4)
                    }
                    LrCSectionHeader(title: "Presets", isExpanded: $presetsExpanded)
                    if presetsExpanded {
                        presetsList.padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private var loupeZoom: Binding<LoupeViewState> {
        Binding(get: { library.viewState }, set: { library.viewState = $0 })
    }

    private var navigator: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                LrCTheme.fieldBackground
                if let image = library.previewImage {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                }
            }
            .frame(height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 2))

            HStack(spacing: 4) {
                zoomChip("Fit", .fit)
                zoomChip("100%", .oneToOne)
                zoomChip("200%", .twoToOne)
            }
        }
    }

    private func zoomChip(_ title: String, _ mode: ZoomMode) -> some View {
        LrCChip(title: title, isOn: library.viewState.mode == mode) {
            library.viewState = LoupeViewState(mode: mode)
        }
    }

    private var foldersList: some View {
        VStack(alignment: .leading, spacing: 0) {
            folderRow(name: "All Photos",
                      count: library.assets.count,
                      isOn: library.folderFilter == nil) {
                library.folderFilter = nil
            }
            ForEach(library.folders) { folder in
                folderRow(name: folder.name,
                          count: library.assets.filter { $0.folderID == folder.id }.count,
                          isOn: library.folderFilter == folder.id) {
                    library.folderFilter = folder.id
                }
            }
            Button {
                showsImporter = true
            } label: {
                Label("Add Folder…", systemImage: "plus")
                    .font(LrCTheme.font(11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(LrCTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.top, 6)
        }
    }

    private func folderRow(name: String, count: Int, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(name).lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(LrCTheme.numeric(10))
                    .foregroundStyle(LrCTheme.textSecondary)
            }
            .font(LrCTheme.font(11))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(isOn ? LrCTheme.chipSelected : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var presetsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(EditPreset.builtIn) { preset in
                Button {
                    library.applyPreset(preset)
                } label: {
                    HStack {
                        Text(preset.name)
                        Spacer()
                        Text(preset.group)
                            .foregroundStyle(LrCTheme.textSecondary)
                    }
                    .font(LrCTheme.font(11))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(library.selectedAsset == nil)
            }
        }
    }

    // MARK: Centre

    @ViewBuilder
    private var centre: some View {
        if library.module == .library {
            LibraryGridView(library: library)
        } else if library.selectedAsset != nil {
            developCanvas
        } else {
            placeholder("Select a photo to start developing")
        }
    }

    private var developCanvas: some View {
        GeometryReader { geometry in
            ZStack {
                LoupeCanvasView(
                    session: library.session,
                    edit: library.currentEdit,
                    metadata: library.selectedAsset?.metadata,
                    fileName: library.selectedAsset?.fileName ?? "",
                    compare: library.compare,
                    isCropEditing: library.tool == .crop,
                    showsInfoOverlay: library.showsInfo,
                    viewState: loupeZoom,
                    onRendererReady: { ready in
                        renderer = ready
                        monitor.attach(to: ready)
                    }
                )

                if library.tool == .crop,
                   let renderer,
                   let frame = cropFrame(in: geometry.size, renderer: renderer) {
                    CropOverlayView(crop: library.cropBinding,
                                    canvasSize: renderer.imageSize,
                                    frame: frame)
                }
            }
        }
    }

    /// Where the crop-mode canvas is drawn, in points. Mirrors the renderer's transform.
    private func cropFrame(in size: CGSize, renderer: DevelopRenderer) -> CGRect? {
        let canvas = renderer.imageSize
        guard canvas.width > 0, canvas.height > 0, displayScale > 0 else { return nil }
        let drawable = CGSize(width: size.width * displayScale, height: size.height * displayScale)
        let scale = renderer.displayScale(viewSize: drawable)
        return CropOverlayView.imageFrame(viewSize: size,
                                          canvasSize: canvas,
                                          pointsPerCanvasPixel: CGFloat(scale) / displayScale,
                                          pan: renderer.viewState.pan,
                                          displayScale: displayScale)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(LrCTheme.font(12))
            .foregroundStyle(LrCTheme.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LrCTheme.canvas)
    }

    // MARK: Right panel

    private var rightPanel: some View {
        LrCPanel {
            ScrollView {
                VStack(spacing: 0) {
                    HistogramView(data: monitor.data,
                                  metadata: library.selectedAsset?.metadata)
                        .padding(10)

                    toolStrip
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)

                    if library.tool == .crop {
                        CropControlsView(crop: library.cropBinding)
                            .padding(10)
                            .background(LrCTheme.panel)
                    }

                    DevelopPanelsView(
                        edit: library.editBinding,
                        hasAIDenoise: library.selectedAsset?.editState.detail.aiDenoise != nil,
                        isDenoising: library.isDenoising,
                        onAIDenoise: { Task { await library.runAIDenoise() } },
                        onRemoveAIDenoise: { Task { await library.removeAIDenoise() } }
                    )
                }
            }
        }
    }

    private var toolStrip: some View {
        HStack(spacing: 4) {
            LrCChip(title: "Crop", systemImage: "crop", isOn: library.tool == .crop, shortcut: "r") {
                library.tool = library.tool == .crop ? .none : .crop
            }
            // Spot and Mask overlays are not built yet; the chips show the planned layout.
            LrCChip(title: "Spot", systemImage: "bandage", isOn: false) {}
                .disabled(true)
            LrCChip(title: "Mask", systemImage: "circle.dashed", isOn: false) {}
                .disabled(true)
            LrCChip(title: "B/A", systemImage: "rectangle.split.2x1", isOn: library.compare != .off) {
                toggleBeforeAfter()
            }
        }
    }

    private func toggleBeforeAfter() {
        library.compare = library.compare == .off ? .before : .off
    }

    // MARK: Keyboard shortcuts

    private var shortcuts: some View {
        ZStack {
            ForEach(0...5, id: \.self) { value in
                hotkey(KeyEquivalent(Character(String(value)))) { library.setRating(value) }
            }
            ForEach(6...9, id: \.self) { value in
                hotkey(KeyEquivalent(Character(String(value)))) {
                    library.setLabel(ColorLabel(shortcutKey: Character(String(value))) ?? .unlabeled)
                }
            }
            hotkey("p") { library.setFlag(.picked) }
            hotkey("x") { library.setFlag(.rejected) }
            hotkey("u") { library.setFlag(.unflagged) }
            hotkey(.leftArrow) { library.step(-1) }
            hotkey(.rightArrow) { library.step(1) }
            hotkey("\\") { toggleBeforeAfter() }
            hotkey("i") { library.showsInfo.toggle() }
            hotkey("r") {
                guard library.module == .develop else { return }
                library.tool = library.tool == .crop ? .none : .crop
            }
            hotkey("e", [.command, .shift]) { showsExport = true }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
    }

    private func hotkey(_ key: KeyEquivalent,
                        _ modifiers: EventModifiers = [],
                        action: @escaping () -> Void) -> some View {
        Button("", action: action)
            .keyboardShortcut(key, modifiers: modifiers)
    }
}

// MARK: - Library grid

struct LibraryGridView: View {
    let library: LibraryStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(LibraryFilterChip.allCases, id: \.self) { chip in
                    LrCChip(title: chip.rawValue, isOn: library.filterChip == chip) {
                        library.filterChip = chip
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(LrCTheme.header)

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 6)], spacing: 6) {
                    ForEach(library.visibleAssets) { asset in
                        ThumbnailView(asset: asset, library: library, size: 132)
                            .onTapGesture(count: 2) {
                                library.select(asset.id)
                                library.module = .develop
                            }
                            .onTapGesture {
                                library.select(asset.id)
                            }
                    }
                }
                .padding(8)
            }
        }
        .background(LrCTheme.canvas)
    }
}
