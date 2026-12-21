//
//  SidecarManager.swift
//  LrPad — Phase 2
//
//  Reads and writes `<fileName>.lrpad.json` next to each original. Originals are
//  never opened for writing. Saves are atomic, debounced, and skipped (or the
//  sidecar removed) when a photo has no edits, rating, flag, label or keywords.
//

import Foundation

// MARK: - Document

struct SidecarDocument: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var sourceFileName: String
    var userState: PhotoUserState
    var savedAt: Date
}

// MARK: - Errors & reports

enum SidecarError: Error, LocalizedError {
    case newerSchema(Int)
    case corrupt(fileName: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .newerSchema(let version):
            return "Sidecar was written by a newer version of the app (schema \(version))."
        case .corrupt(let fileName, let reason):
            return "Sidecar \(fileName) could not be read: \(reason)"
        }
    }
}

struct SidecarLoadReport: Sendable {
    var states: [UUID: PhotoUserState] = [:]
    var failures: [UUID: String] = [:]

    /// Returns the assets with their persisted user state merged in.
    func applied(to assets: [PhotoAsset]) -> [PhotoAsset] {
        assets.map { asset in
            guard let state = states[asset.id] else { return asset }
            var copy = asset
            copy.userState = state
            return copy
        }
    }
}

extension PhotoUserState {
    /// True when nothing worth persisting is set (modification date is ignored).
    var isPristine: Bool {
        var copy = self
        copy.modifiedAt = nil
        return copy == PhotoUserState()
    }
}

// MARK: - Manager

actor SidecarManager {

    private struct PendingSave {
        var asset: PhotoAsset
        var folder: CatalogFolder
        var task: Task<Void, Never>
    }

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var pending: [UUID: PendingSave] = [:]
    private var failedSaves: [UUID: String] = [:]

    init() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    // MARK: Loading

    /// Loads one sidecar. Returns `nil` when none exists.
    func load(for asset: PhotoAsset, in folder: CatalogFolder) throws -> PhotoUserState? {
        try folder.withAccess { (root: URL) throws -> PhotoUserState? in
            try readSidecar(at: asset.sidecarURL(inFolderRoot: root))
        }
    }

    /// Loads sidecars for many assets of one folder under a single security-scoped
    /// access session. Unreadable files are reported, never deleted.
    func loadAll(for assets: [PhotoAsset], in folder: CatalogFolder) throws -> SidecarLoadReport {
        try folder.withAccess { (root: URL) throws -> SidecarLoadReport in
            var report = SidecarLoadReport()
            for asset in assets where asset.folderID == folder.id {
                if Task.isCancelled { break }
                do {
                    if let state = try readSidecar(at: asset.sidecarURL(inFolderRoot: root)) {
                        report.states[asset.id] = state
                    }
                } catch {
                    report.failures[asset.id] = error.localizedDescription
                }
            }
            return report
        }
    }

    // MARK: Saving

    /// Writes immediately (cancels any queued debounced save for the asset).
    func save(_ asset: PhotoAsset, in folder: CatalogFolder) throws {
        if let queued = pending.removeValue(forKey: asset.id) {
            queued.task.cancel()
        }
        failedSaves[asset.id] = nil
        try performSave(asset, in: folder)
    }

    /// Queues a save, coalescing rapid slider changes. Latest state wins.
    func scheduleSave(_ asset: PhotoAsset,
                      in folder: CatalogFolder,
                      delay: Duration = .milliseconds(600)) {
        pending[asset.id]?.task.cancel()
        let assetID = asset.id
        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.commitPending(assetID: assetID)
        }
        pending[assetID] = PendingSave(asset: asset, folder: folder, task: task)
    }

    /// Writes everything still queued. Call when leaving Develop or backgrounding.
    func flush() {
        let queued = pending
        pending.removeAll()
        for (id, item) in queued {
            item.task.cancel()
            do {
                try performSave(item.asset, in: item.folder)
            } catch {
                failedSaves[id] = error.localizedDescription
            }
        }
    }

    /// Returns and clears errors from background saves so the UI can surface them once.
    func takeSaveFailures() -> [UUID: String] {
        let result = failedSaves
        failedSaves.removeAll()
        return result
    }

    // MARK: Deleting

    func deleteSidecar(for asset: PhotoAsset, in folder: CatalogFolder) throws {
        if let queued = pending.removeValue(forKey: asset.id) {
            queued.task.cancel()
        }
        try folder.withAccess { (root: URL) throws -> Void in
            let url = asset.sidecarURL(inFolderRoot: root)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Internals

    private func commitPending(assetID: UUID) {
        guard let item = pending.removeValue(forKey: assetID) else { return }
        do {
            try performSave(item.asset, in: item.folder)
        } catch {
            failedSaves[assetID] = error.localizedDescription
        }
    }

    private func performSave(_ asset: PhotoAsset, in folder: CatalogFolder) throws {
        try folder.withAccess { (root: URL) throws -> Void in
            let url = asset.sidecarURL(inFolderRoot: root)
            let fileManager = FileManager.default

            if asset.userState.isPristine {
                if fileManager.fileExists(atPath: url.path) {
                    try fileManager.removeItem(at: url)
                }
                return
            }

            var state = asset.userState
            if state.modifiedAt == nil { state.modifiedAt = Date() }
            let document = SidecarDocument(
                schemaVersion: SidecarDocument.currentSchemaVersion,
                sourceFileName: asset.fileName,
                userState: state,
                savedAt: Date()
            )
            let data = try encoder.encode(document)
            try data.write(to: url, options: .atomic)
        }
    }

    private func readSidecar(at url: URL) throws -> PhotoUserState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let document: SidecarDocument
        do {
            document = try decoder.decode(SidecarDocument.self, from: data)
        } catch {
            throw SidecarError.corrupt(fileName: url.lastPathComponent, reason: String(describing: error))
        }
        guard document.schemaVersion <= SidecarDocument.currentSchemaVersion else {
            throw SidecarError.newerSchema(document.schemaVersion)
        }
        return Self.migrate(document).userState
    }

    /// Hook for future schema upgrades. Version 1 needs no migration.
    private static func migrate(_ document: SidecarDocument) -> SidecarDocument {
        document
    }
}
