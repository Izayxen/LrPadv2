//
//  PhotoAsset.swift
//  LrPad — Phase 1
//
//  Catalog identity types: folders (security-scoped), assets, capture metadata,
//  and the user-editable state that is persisted to JSON sidecars.
//

import Foundation
import CoreGraphics

// MARK: - File kinds

enum PhotoFileKind: String, Codable, CaseIterable, Sendable {
    case sonyARW, dng, otherRAW, jpeg, heif, tiff, png, unsupported

    init(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "arw": self = .sonyARW
        case "dng": self = .dng
        case "cr2", "cr3", "nef", "nrw", "raf", "orf", "rw2", "pef", "srw": self = .otherRAW
        case "jpg", "jpeg": self = .jpeg
        case "heic", "heif": self = .heif
        case "tif", "tiff": self = .tiff
        case "png": self = .png
        default: self = .unsupported
        }
    }

    var isRAW: Bool { self == .sonyARW || self == .dng || self == .otherRAW }
    var isSupported: Bool { self != .unsupported }

    static let supportedExtensions: Set<String> = [
        "arw", "dng", "cr2", "cr3", "nef", "nrw", "raf", "orf", "rw2", "pef", "srw",
        "jpg", "jpeg", "heic", "heif", "tif", "tiff", "png"
    ]
}

// MARK: - Flags, ratings, labels

enum PickFlag: Int, Codable, CaseIterable, Sendable {
    case rejected = -1
    case unflagged = 0
    case picked = 1

    /// LrC shortcuts: P = pick, X = reject, U = unflag.
    init?(shortcutKey: Character) {
        switch Character(shortcutKey.lowercased()) {
        case "p": self = .picked
        case "x": self = .rejected
        case "u": self = .unflagged
        default: return nil
        }
    }
}

enum ColorLabel: Int, Codable, CaseIterable, Sendable {
    case unlabeled = 0, red, yellow, green, blue, purple

    /// LrC shortcuts: 6 red, 7 yellow, 8 green, 9 blue (purple has none by default).
    init?(shortcutKey: Character) {
        switch shortcutKey {
        case "6": self = .red
        case "7": self = .yellow
        case "8": self = .green
        case "9": self = .blue
        default: return nil
        }
    }

    var hex: UInt32? {
        switch self {
        case .unlabeled: return nil
        case .red: return 0xE5483F
        case .yellow: return 0xE6C229
        case .green: return 0x4CAF50
        case .blue: return 0x3D7BE5
        case .purple: return 0x9B59D0
        }
    }
}

// MARK: - Capture metadata

/// Filled by `SonyEXIFParser` (Phase 2). Every field is optional-friendly so a
/// partially readable file still renders in the loupe overlay.
struct CaptureMetadata: Codable, Equatable, Hashable, Sendable {
    var cameraMake: String?
    var cameraModel: String?
    var lensModel: String?
    var captureDate: Date?
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0
    var exifOrientation: Int = 1          // 1...8, CGImagePropertyOrientation raw values
    var focalLength: Double?              // mm
    var focalLength35mm: Double?
    var aperture: Double?                 // f-number
    var shutterSpeed: Double?             // seconds
    var iso: Int?
    var exposureBias: Double?             // EV

    /// Dimensions after applying EXIF orientation (orientations 5...8 swap axes).
    var orientedSize: (width: Int, height: Int) {
        (5...8).contains(exifOrientation) ? (pixelHeight, pixelWidth) : (pixelWidth, pixelHeight)
    }

    var dimensionsString: String? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        let size = orientedSize
        return "\(size.width) × \(size.height)"
    }

    var focalLengthString: String? {
        focalLength.map { "\(Int($0.rounded())) mm" }
    }

    var apertureString: String? {
        aperture.map { value in
            let text = String(format: "%.1f", value)
            return "f/" + (text.hasSuffix(".0") ? String(text.dropLast(2)) : text)
        }
    }

    var shutterSpeedString: String? {
        guard let t = shutterSpeed, t > 0 else { return nil }
        if t >= 0.3 {
            let text = String(format: "%.1f", t)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + " sec"
        }
        return "1/\(Int((1 / t).rounded())) sec"
    }

    var isoString: String? {
        iso.map { "ISO \($0)" }
    }

    /// Loupe overlay line 2, e.g. `400 mm   f/6.3   1/2500 sec   ISO 3200`.
    var exposureLine: String {
        [focalLengthString, apertureString, shutterSpeedString, isoString]
            .compactMap { $0 }
            .joined(separator: "   ")
    }

    /// Loupe overlay line 1, e.g. `DSC01234.ARW  |  12/21/2026, 2:03:11 PM  |  6192 × 4128`.
    func infoLine1(fileName: String) -> String {
        var parts = [fileName]
        if let date = captureDate {
            parts.append(date.formatted(date: .numeric, time: .standard))
        }
        if let dimensions = dimensionsString {
            parts.append(dimensions)
        }
        return parts.joined(separator: "  |  ")
    }
}

// MARK: - User state (what the sidecar persists)

struct PhotoUserState: Codable, Equatable, Hashable, Sendable {
    var rating: Int = 0                    // 0...5
    var pickFlag: PickFlag = .unflagged
    var colorLabel: ColorLabel = .unlabeled
    var keywords: [String] = []
    var edit = EditState()
    var modifiedAt: Date?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case rating, pickFlag, colorLabel, keywords, edit, modifiedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rating = min(max(try c.decodeIfPresent(Int.self, forKey: .rating) ?? 0, 0), 5)
        pickFlag = try c.decodeIfPresent(PickFlag.self, forKey: .pickFlag) ?? .unflagged
        colorLabel = try c.decodeIfPresent(ColorLabel.self, forKey: .colorLabel) ?? .unlabeled
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        edit = try c.decodeIfPresent(EditState.self, forKey: .edit) ?? EditState()
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt)
    }

    mutating func setRating(_ value: Int) {
        rating = min(max(value, 0), 5)
        modifiedAt = Date()
    }

    mutating func touch() {
        modifiedAt = Date()
    }
}

// MARK: - Catalog folder (security-scoped)

struct CatalogFolder: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var parentID: UUID?
    var bookmarkData: Data
    var isExternal: Bool = false
    var imageCount: Int = 0

    /// Create while the picker-provided URL is still accessible.
    /// On iOS a plain bookmark taken from a document-picker URL carries the
    /// security scope implicitly (`.withSecurityScope` is macOS-only).
    static func makeBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func resolveURL() throws -> (url: URL, isStale: Bool) {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmarkData, options: [], relativeTo: nil,
                          bookmarkDataIsStale: &stale)
        return (url, stale)
    }

    /// Runs `body` with security-scoped access open on the folder root.
    func withAccess<T>(_ body: (URL) throws -> T) throws -> T {
        let url = try resolveURL().url
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }

    func withAccessAsync<T>(_ body: (URL) async throws -> T) async throws -> T {
        let url = try resolveURL().url
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        return try await body(url)
    }
}

// MARK: - Photo asset

struct PhotoAsset: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var folderID: UUID
    /// Path relative to the folder root, forward slashes, includes the file name.
    var relativePath: String
    var fileSize: Int64
    var fileModificationDate: Date?
    var importedAt: Date
    var metadata: CaptureMetadata?
    var userState: PhotoUserState

    init(id: UUID = UUID(),
         folderID: UUID,
         relativePath: String,
         fileSize: Int64 = 0,
         fileModificationDate: Date? = nil,
         importedAt: Date = Date(),
         metadata: CaptureMetadata? = nil,
         userState: PhotoUserState = PhotoUserState()) {
        self.id = id
        self.folderID = folderID
        self.relativePath = relativePath
        self.fileSize = fileSize
        self.fileModificationDate = fileModificationDate
        self.importedAt = importedAt
        self.metadata = metadata
        self.userState = userState
    }

    // MARK: Naming

    var fileName: String { String(relativePath.split(separator: "/").last ?? "") }
    var fileExtension: String { URL(fileURLWithPath: fileName).pathExtension }
    var baseName: String { URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent }
    var kind: PhotoFileKind { PhotoFileKind(fileExtension: fileExtension) }

    /// Full file name is used so DSC0001.ARW and DSC0001.JPG never collide.
    var sidecarFileName: String { "\(fileName).lrpad.json" }

    func fileURL(inFolderRoot root: URL) -> URL {
        root.appending(path: relativePath, directoryHint: .notDirectory)
    }

    func sidecarURL(inFolderRoot root: URL) -> URL {
        fileURL(inFolderRoot: root)
            .deletingLastPathComponent()
            .appending(path: sidecarFileName, directoryHint: .notDirectory)
    }

    // MARK: Convenience accessors

    var rating: Int {
        get { userState.rating }
        set { userState.setRating(newValue) }
    }

    var pickFlag: PickFlag {
        get { userState.pickFlag }
        set { userState.pickFlag = newValue; userState.touch() }
    }

    var colorLabel: ColorLabel {
        get { userState.colorLabel }
        set { userState.colorLabel = newValue; userState.touch() }
    }

    var editState: EditState {
        get { userState.edit }
        set { userState.edit = newValue; userState.touch() }
    }

    var hasEdits: Bool { !userState.edit.isDefault }
    var captureDate: Date? { metadata?.captureDate }

    /// Oriented width / height, if metadata is known.
    var aspectRatio: Double? {
        guard let size = metadata?.orientedSize, size.width > 0, size.height > 0 else { return nil }
        return Double(size.width) / Double(size.height)
    }
}
