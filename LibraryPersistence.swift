//
//  LibraryPersistence.swift
//  LrPad — Integration
//
//  Saves the folder list (with security-scoped bookmarks) between launches.
//  Assets are not stored here: they are rebuilt by scanning each folder, and the
//  per-photo edits come back from the JSON sidecars next to the originals.
//
//  Stale bookmarks (the system marks them when a folder moves or is re-granted)
//  are refreshed on load while access is still available, so the folder keeps
//  working without the user re-adding it.
//

import Foundation

enum LibraryPersistence {

    private struct Snapshot: Codable {
        var version: Int = 1
        var folders: [CatalogFolder]
    }

    /// `Application Support/LrPad/folders.json`
    static func fileURL() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask,
                                                  appropriateFor: nil,
                                                  create: true)
        let directory = support.appending(path: "LrPad", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "folders.json", directoryHint: .notDirectory)
    }

    /// Returns an empty list when nothing is saved or the file cannot be read.
    static func loadFolders() -> [CatalogFolder] {
        guard let url = try? fileURL(),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            return []
        }
        return refreshingStaleBookmarks(snapshot.folders)
    }

    static func saveFolders(_ folders: [CatalogFolder]) throws {
        let url = try fileURL()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Snapshot(folders: folders))
        try data.write(to: url, options: .atomic)
    }

    /// Re-creates any bookmark the system reports as stale. A folder whose bookmark
    /// no longer resolves is returned unchanged, so it can be retried on the next launch.
    static func refreshingStaleBookmarks(_ folders: [CatalogFolder]) -> [CatalogFolder] {
        folders.map { folder in
            guard let resolved = try? folder.resolveURL(), resolved.isStale else { return folder }
            let started = resolved.url.startAccessingSecurityScopedResource()
            defer { if started { resolved.url.stopAccessingSecurityScopedResource() } }
            guard let fresh = try? CatalogFolder.makeBookmark(for: resolved.url) else { return folder }
            var updated = folder
            updated.bookmarkData = fresh
            return updated
        }
    }
}

extension CatalogFolder {
    /// True when this saved folder resolves to the same location as `url`.
    func refers(to url: URL) -> Bool {
        guard let resolved = try? resolveURL().url else { return false }
        return resolved.standardizedFileURL.path == url.standardizedFileURL.path
    }
}
