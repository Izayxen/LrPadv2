//
//  ExportSheetView.swift
//  LrPad — Phase 6
//
//  Batch export of developed photos. Each file is rendered the same way the loupe
//  renders it (decode, edit chain, crop), so exports match what the user sees.
//    • Scope: selected photo, or every visible photo in the filter
//    • Formats: JPEG, 16-bit TIFF, HEIF; sRGB or Display P3 output
//    • Long edge: original, 4000, 2048, 1024, or custom
//    • Source EXIF is copied when the toggle is on, minus fields that no longer match
//    • AI-denoised photos export from their stored stack
//  The batch runs in one detached task that streams progress back to the main
//  actor. Cancel stops after the current file, and files already written are kept.
//

import SwiftUI
import UniformTypeIdentifiers
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

// MARK: - Options (Sendable value types)

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case jpeg, tiff16, heif

    var id: String { rawValue }

    var title: String {
        switch self {
        case .jpeg: return "JPEG"
        case .tiff16: return "TIFF 16-bit"
        case .heif: return "HEIF"
        }
    }

    var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .tiff16: return "tif"
        case .heif: return "heic"
        }
    }

    var typeIdentifier: String {
        switch self {
        case .jpeg: return UTType.jpeg.identifier
        case .tiff16: return UTType.tiff.identifier
        case .heif: return UTType.heic.identifier
        }
    }

    /// Lossy formats take a quality setting; TIFF is always lossless.
    var usesQuality: Bool { self != .tiff16 }

    /// 16-bit output keeps the extra tonal range of the working space.
    var pixelFormat: CIFormat { self == .tiff16 ? .RGBA16 : .RGBA8 }
}

enum ExportColorSpace: String, CaseIterable, Identifiable, Sendable {
    case sRGB, displayP3

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sRGB: return "sRGB"
        case .displayP3: return "Display P3"
        }
    }

    var colorSpaceName: CFString {
        switch self {
        case .sRGB: return CGColorSpace.sRGB
        case .displayP3: return CGColorSpace.displayP3
        }
    }
}

enum ExportSize: String, CaseIterable, Identifiable, Sendable {
    case original, px4000, px2048, px1024, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "Original"
        case .px4000: return "4000 px"
        case .px2048: return "2048 px"
        case .px1024: return "1024 px"
        case .custom: return "Custom"
        }
    }

    /// Long edge for the fixed presets. `nil` for Original and Custom.
    var fixedPixels: Int? {
        switch self {
        case .px4000: return 4000
        case .px2048: return 2048
        case .px1024: return 1024
        case .original, .custom: return nil
        }
    }
}

enum ExportScope: String, CaseIterable, Identifiable, Sendable {
    case selected, visible

    var id: String { rawValue }

    var title: String {
        switch self {
        case .selected: return "Selected Photo"
        case .visible: return "Visible Photos"
        }
    }
}

struct ExportOptions: Sendable, Equatable {
    var format: ExportFormat = .jpeg
    var colorSpace: ExportColorSpace = .sRGB
    /// Long edge in pixels. `nil` keeps the original size.
    var longEdge: Int?
    /// 0.5...1.0. Used by JPEG and HEIF only.
    var jpegQuality: Double = 0.9
    var includeEXIF = true
}

struct ExportTarget: Sendable {
    struct Item: Sendable {
        let asset: PhotoAsset
        let folder: CatalogFolder
    }

    let items: [Item]
}

struct ExportSummary: Sendable, Equatable {
    var exported = 0
    var failures: [String] = []
    var cancelled = false
}

struct ExportUpdate: Sendable {
    let done: Int
    let total: Int
    let summary: ExportSummary
}

enum ExportError: Error, LocalizedError {
    case renderFailed(String)
    case destinationFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .renderFailed(let name): return "Could not render \(name)."
        case .destinationFailed(let name): return "Could not create \(name)."
        case .writeFailed(let name): return "Could not write \(name)."
        }
    }
}

// MARK: - Runner

enum ExportRunner {

    /// Runs the whole batch on a detached task and streams one update per file.
    /// Ending the consuming task cancels the batch after the current file.
    static func updates(target: ExportTarget,
                        options: ExportOptions,
                        directory: URL,
                        engine: RAWDecodeEngine,
                        denoiser: AIDenoiseEngine) -> AsyncStream<ExportUpdate> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                let context = AIDenoiseEngine.makeContext()
                let total = target.items.count
                var summary = ExportSummary()
                var done = 0

                for item in target.items {
                    if Task.isCancelled { break }
                    do {
                        _ = try ExportRunner.exportItem(item,
                                           options: options,
                                           directory: directory,
                                           engine: engine,
                                           denoiser: denoiser,
                                           context: context)
                        summary.exported += 1
                    } catch {
                        summary.failures.append("\(item.asset.fileName): \(error.localizedDescription)")
                    }
                    done += 1
                    continuation.yield(ExportUpdate(done: done, total: total, summary: summary))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: One file

    /// Renders and writes one asset. Synchronous: call only from a detached task.
    static func exportItem(_ item: ExportTarget.Item,
                           options: ExportOptions,
                           directory: URL,
                           engine: RAWDecodeEngine,
                           denoiser: AIDenoiseEngine,
                           context: CIContext) throws -> URL {
        let edit = item.asset.editState
        let decodeOptions = DecodeOptions(quality: .full, maxLongEdge: options.longEdge)

        // The as-shot white balance comes from the RAW even when a denoised stack is used.
        let raw = try engine.openSession(for: item.asset, in: item.folder, options: decodeOptions)
        let session: any RAWDecodeSession
        if let record = edit.detail.aiDenoise, record.outputFileName != nil {
            session = try denoiser.loadStack(for: item.asset,
                                             record: record,
                                             in: item.folder,
                                             asShot: raw.asShotWhiteBalance)
        } else {
            session = raw
        }

        // Mirrors DevelopRenderer.update(edit:) so exports match the loupe.
        let rawControlled = session.supportsRAWParameters
        let parameters = rawControlled ? RAWDecodeParameters(from: edit) : RAWDecodeParameters()
        let base = try session.render(parameters: parameters)

        var chainOptions = ChainOptions()
        chainOptions.renderScale = session.renderScale
        chainOptions.appliesExposureAndWB = !rawControlled
        chainOptions.asShotWhiteBalance = session.asShotWhiteBalance
        chainOptions.geometry = .cropped

        let processed = DevelopFilterChain().process(base: base, edit: edit, options: chainOptions)
        let image = fit(processed, longEdge: options.longEdge)

        let rect = image.extent.integral
        guard rect.width >= 1, rect.height >= 1 else {
            throw ExportError.renderFailed(item.asset.fileName)
        }
        guard let space = CGColorSpace(name: options.colorSpace.colorSpaceName),
              let cgImage = context.createCGImage(image,
                                                  from: rect,
                                                  format: options.format.pixelFormat,
                                                  colorSpace: space) else {
            throw ExportError.renderFailed(item.asset.fileName)
        }

        let url = uniqueURL(base: item.asset.baseName, ext: options.format.fileExtension, in: directory)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL,
                                                                options.format.typeIdentifier as CFString,
                                                                1, nil) else {
            throw ExportError.destinationFailed(url.lastPathComponent)
        }
        CGImageDestinationAddImage(destination, cgImage,
                                   properties(for: item, options: options) as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ExportError.writeFailed(url.lastPathComponent)
        }
        return url
    }

    /// Scales the image so its long edge is at most `longEdge`. Only shrinks.
    static func fit(_ image: CIImage, longEdge: Int?) -> CIImage {
        guard let longEdge else { return image }
        let extent = image.extent
        let current = max(extent.width, extent.height)
        let target = CGFloat(longEdge)
        guard current > target, current > 0 else { return image }

        let resize = CIFilter.lanczosScaleTransform()
        resize.inputImage = image
        resize.scale = Float(target / current)
        resize.aspectRatio = 1
        return resize.outputImage ?? image
    }

    /// Chooses `base.ext`, or `base 2.ext`, `base 3.ext`… so nothing is overwritten.
    static func uniqueURL(base: String, ext: String, in directory: URL) -> URL {
        var candidate = directory.appending(path: "\(base).\(ext)", directoryHint: .notDirectory)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appending(path: "\(base) \(index).\(ext)", directoryHint: .notDirectory)
            index += 1
        }
        return candidate
    }

    // MARK: Metadata

    static func properties(for item: ExportTarget.Item, options: ExportOptions) -> [CFString: Any] {
        var result: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if options.format.usesQuality {
            result[kCGImageDestinationLossyCompressionQuality] = options.jpegQuality
        }
        guard options.includeEXIF, let source = sourceProperties(for: item) else { return result }

        for group in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary] {
            guard var dictionary = source[group] as? [CFString: Any] else { continue }
            // These describe the original pixels and orientation, which no longer apply.
            dictionary[kCGImagePropertyExifPixelXDimension] = nil
            dictionary[kCGImagePropertyExifPixelYDimension] = nil
            dictionary["ImageWidth" as CFString] = nil
            dictionary["ImageLength" as CFString] = nil
            dictionary[kCGImagePropertyTIFFOrientation] = nil
            result[group] = dictionary
        }
        return result
    }

    static func sourceProperties(for item: ExportTarget.Item) -> [CFString: Any]? {
        try? item.folder.withAccess { (root: URL) throws -> [CFString: Any]? in
            let url = item.asset.fileURL(inFolderRoot: root)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        }
    }
}

// MARK: - Sheet

struct ExportSheetView: View {
    let library: LibraryStore

    @Environment(\.dismiss) private var dismiss

    @State private var format: ExportFormat = .jpeg
    @State private var colorSpace: ExportColorSpace = .sRGB
    @State private var sizePreset: ExportSize = .original
    @State private var customEdge = 3000
    @State private var jpegQuality = 0.9
    @State private var includeEXIF = true
    @State private var scope: ExportScope = .selected

    /// Holds the chosen folder's security scope for as long as the sheet is open.
    @State private var destinationAccess: SecurityScopedAccess?
    @State private var showsFolderPicker = false

    @State private var exportTask: Task<Void, Never>?
    @State private var isRunning = false
    @State private var done = 0
    @State private var total = 0
    @State private var summary: ExportSummary?

    // MARK: Derived

    private var targetItems: [ExportTarget.Item] {
        let assets: [PhotoAsset]
        switch scope {
        case .selected: assets = library.selectedAsset.map { [$0] } ?? []
        case .visible: assets = library.visibleAssets
        }
        return assets.compactMap { asset in
            library.folder(for: asset).map { ExportTarget.Item(asset: asset, folder: $0) }
        }
    }

    private var resolvedLongEdge: Int? {
        switch sizePreset {
        case .original: return nil
        case .custom: return min(max(customEdge, 256), 12000)
        default: return sizePreset.fixedPixels
        }
    }

    private var options: ExportOptions {
        ExportOptions(format: format,
                      colorSpace: colorSpace,
                      longEdge: resolvedLongEdge,
                      jpegQuality: jpegQuality,
                      includeEXIF: includeEXIF)
    }

    private var canExport: Bool {
        destinationAccess != nil && !targetItems.isEmpty && !isRunning
    }

    private var countLabel: String {
        let count = targetItems.count
        return "\(count) photo\(count == 1 ? "" : "s")"
    }

    // MARK: Body

    var body: some View {
        NavigationStack {
            Form {
                Section("Photos") {
                    Picker("Scope", selection: $scope) {
                        ForEach(ExportScope.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(isRunning || library.selectedAsset == nil)

                    Text("\(countLabel) will be exported")
                        .font(LrCTheme.font(11))
                        .foregroundStyle(LrCTheme.textSecondary)
                }

                Section("File") {
                    Picker("Format", selection: $format) {
                        ForEach(ExportFormat.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }

                    Picker("Colour Space", selection: $colorSpace) {
                        ForEach(ExportColorSpace.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }

                    Picker("Long Edge", selection: $sizePreset) {
                        ForEach(ExportSize.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }

                    if sizePreset == .custom {
                        Stepper("Long edge: \(resolvedLongEdge ?? customEdge) px",
                                value: $customEdge, in: 256...12000, step: 256)
                    }

                    if format.usesQuality {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Quality \(Int((jpegQuality * 100).rounded()))%")
                            Slider(value: $jpegQuality, in: 0.5...1.0, step: 0.05)
                        }
                    }

                    Toggle("Include EXIF", isOn: $includeEXIF)
                }

                Section("Destination") {
                    Button {
                        showsFolderPicker = true
                    } label: {
                        LabeledContent("Folder") {
                            Text(destinationAccess?.url.lastPathComponent ?? "Choose…")
                                .foregroundStyle(LrCTheme.textSecondary)
                        }
                    }
                    .disabled(isRunning)
                }

                Section {
                    if isRunning {
                        ProgressView(value: Double(done), total: Double(max(total, 1)))
                        HStack {
                            Text("Exporting \(done) of \(total)")
                                .font(LrCTheme.numeric(12))
                            Spacer()
                            Button("Cancel", role: .destructive) {
                                exportTask?.cancel()
                            }
                        }
                    } else {
                        Button {
                            startExport()
                        } label: {
                            Label("Export \(countLabel)", systemImage: "square.and.arrow.up")
                        }
                        .disabled(!canExport)
                    }

                    if let summary {
                        summaryView(summary)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .listRowBackground(LrCTheme.panel)
            .background(LrCTheme.canvas)
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .disabled(isRunning)
                }
            }
            .fileImporter(isPresented: $showsFolderPicker,
                          allowedContentTypes: [.folder],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    // Replacing the value releases the previous folder's access.
                    destinationAccess = SecurityScopedAccess(url: url)
                }
            }
        }
        .onAppear {
            if library.selectedAsset == nil { scope = .visible }
        }
        .onDisappear {
            // Closing the sheet mid-batch stops the work; written files are kept.
            exportTask?.cancel()
        }
    }

    // MARK: Summary

    @ViewBuilder
    private func summaryView(_ summary: ExportSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summaryLine(summary))
                .font(LrCTheme.font(12, weight: .semibold))
            ForEach(Array(summary.failures.prefix(5).enumerated()), id: \.offset) { _, failure in
                Text(failure)
                    .font(LrCTheme.font(11))
                    .foregroundStyle(LrCTheme.flagReject)
            }
            if summary.failures.count > 5 {
                Text("…and \(summary.failures.count - 5) more")
                    .font(LrCTheme.font(11))
                    .foregroundStyle(LrCTheme.textSecondary)
            }
        }
    }

    private func summaryLine(_ summary: ExportSummary) -> String {
        var text = "Exported \(summary.exported) of \(total)"
        if summary.cancelled { text += " · cancelled" }
        if !summary.failures.isEmpty { text += " · \(summary.failures.count) failed" }
        return text
    }

    // MARK: Actions

    private func startExport() {
        let items = targetItems
        guard let access = destinationAccess, !items.isEmpty, !isRunning else { return }

        let target = ExportTarget(items: items)
        let batchOptions = options
        let directory = access.url
        let engine = library.engine
        let denoiser = library.denoiser

        isRunning = true
        done = 0
        total = items.count
        summary = nil

        exportTask = Task {
            defer {
                isRunning = false
                exportTask = nil
            }
            var latest = ExportSummary()
            let updates = ExportRunner.updates(target: target,
                                               options: batchOptions,
                                               directory: directory,
                                               engine: engine,
                                               denoiser: denoiser)
            for await update in updates {
                done = update.done
                total = update.total
                latest = update.summary
            }
            latest.cancelled = Task.isCancelled
            summary = latest
        }
    }
}
