//
//  SonyEXIFParser.swift
//  LrPad — Phase 2
//
//  Reads capture metadata from ARW / JPEG / HEIF / DNG via ImageIO
//  (CGImageSourceCopyPropertiesAtIndex) and scans folders into PhotoAssets.
//  Metadata reads never decode pixels, so they stay fast on external SSDs.
//

import Foundation
import ImageIO

// MARK: - Errors

enum MetadataParseError: Error, LocalizedError {
    case cannotOpenFile(String)
    case noImageProperties(String)

    var errorDescription: String? {
        switch self {
        case .cannotOpenFile(let name): return "Could not open \(name)."
        case .noImageProperties(let name): return "No readable image properties in \(name)."
        }
    }
}

// MARK: - Parser

enum SonyEXIFParser {

    /// Parses capture metadata synchronously. Call off the main thread.
    static func parse(url: URL) throws -> CaptureMetadata {
        let name = url.lastPathComponent
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else {
            throw MetadataParseError.cannotOpenFile(name)
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { throw MetadataParseError.noImageProperties(name) }

        // Some RAW containers expose several images (full-size, preview, thumbnail).
        // Use the largest for pixel dimensions, but keep image 0 as an EXIF fallback.
        let primary = properties(of: source, at: 0, options: options)
        var largest = primary
        var largestArea = area(of: primary)
        if count > 1 {
            for index in 1..<count {
                let candidate = properties(of: source, at: index, options: options)
                let candidateArea = area(of: candidate)
                if candidateArea > largestArea {
                    largest = candidate
                    largestArea = candidateArea
                }
            }
        }
        guard !primary.isEmpty || !largest.isEmpty else {
            throw MetadataParseError.noImageProperties(name)
        }

        func dictionary(_ key: CFString) -> [CFString: Any] {
            (largest[key] as? [CFString: Any]) ?? (primary[key] as? [CFString: Any]) ?? [:]
        }

        let exif = dictionary(kCGImagePropertyExifDictionary)
        let tiff = dictionary(kCGImagePropertyTIFFDictionary)
        let aux = dictionary(kCGImagePropertyExifAuxDictionary)

        var meta = CaptureMetadata()
        meta.cameraMake = clean(tiff[kCGImagePropertyTIFFMake] as? String)
        meta.cameraModel = clean(tiff[kCGImagePropertyTIFFModel] as? String)
        meta.lensModel = clean(exif[kCGImagePropertyExifLensModel] as? String)
            ?? clean(aux[kCGImagePropertyExifAuxLensModel] as? String)

        meta.pixelWidth = int(largest[kCGImagePropertyPixelWidth]) ?? int(exif[kCGImagePropertyExifPixelXDimension]) ?? 0
        meta.pixelHeight = int(largest[kCGImagePropertyPixelHeight]) ?? int(exif[kCGImagePropertyExifPixelYDimension]) ?? 0

        let orientation = int(largest[kCGImagePropertyOrientation])
            ?? int(primary[kCGImagePropertyOrientation])
            ?? int(tiff[kCGImagePropertyTIFFOrientation])
            ?? 1
        meta.exifOrientation = (1...8).contains(orientation) ? orientation : 1

        meta.focalLength = double(exif[kCGImagePropertyExifFocalLength])
        meta.focalLength35mm = double(exif[kCGImagePropertyExifFocalLenIn35mmFilm])
        meta.aperture = double(exif[kCGImagePropertyExifFNumber])
        meta.shutterSpeed = double(exif[kCGImagePropertyExifExposureTime])
        meta.exposureBias = double(exif[kCGImagePropertyExifExposureBiasValue])

        if let list = exif[kCGImagePropertyExifISOSpeedRatings] as? [Any], let first = list.first {
            meta.iso = int(first)
        }
        if meta.iso == nil {
            meta.iso = int(exif[kCGImagePropertyExifISOSpeed])
        }

        let dateText = (exif[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (tiff[kCGImagePropertyTIFFDateTime] as? String)
        if let dateText {
            meta.captureDate = parseEXIFDate(
                dateText,
                subsecond: exif[kCGImagePropertyExifSubsecTimeOriginal] as? String,
                offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String
            )
        }
        return meta
    }

    /// Off-main-thread convenience that honours task cancellation.
    static func parseAsync(url: URL) async throws -> CaptureMetadata {
        let task = Task.detached(priority: .userInitiated) { try parse(url: url) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: Date parsing

    /// Parses `yyyy:MM:dd HH:mm:ss` (also `-` and `T` separators). When the file
    /// has no `OffsetTimeOriginal`, the wall-clock time is interpreted in the
    /// device's current time zone, so it displays exactly as the camera recorded it.
    static func parseEXIFDate(_ text: String, subsecond: String? = nil, offset: String? = nil) -> Date? {
        let fields = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == ":" || $0 == " " || $0 == "-" || $0 == "T" })
            .compactMap { Int($0) }
        guard fields.count >= 6, fields[0] > 1900 else { return nil }

        var components = DateComponents()
        components.year = fields[0]
        components.month = fields[1]
        components.day = fields[2]
        components.hour = fields[3]
        components.minute = fields[4]
        components.second = fields[5]

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone(fromOffset: offset) ?? .current
        guard var date = calendar.date(from: components) else { return nil }

        if let subsecond {
            let digits = subsecond.filter(\.isNumber)
            if !digits.isEmpty, let fraction = Double("0." + digits) {
                date = date.addingTimeInterval(fraction)
            }
        }
        return date
    }

    /// Accepts `+11:00`, `-0500`, `+09`.
    static func timeZone(fromOffset offset: String?) -> TimeZone? {
        guard let offset = offset?.trimmingCharacters(in: .whitespaces), let sign = offset.first,
              sign == "+" || sign == "-" else { return nil }
        let digits = offset.dropFirst().filter(\.isNumber)
        guard digits.count == 2 || digits.count == 4,
              let hours = Int(digits.prefix(2)) else { return nil }
        let minutes = digits.count == 4 ? (Int(digits.suffix(2)) ?? 0) : 0
        let seconds = (hours * 3600 + minutes * 60) * (sign == "-" ? -1 : 1)
        return TimeZone(secondsFromGMT: seconds)
    }

    // MARK: Helpers

    private static func properties(of source: CGImageSource, at index: Int, options: CFDictionary) -> [CFString: Any] {
        (CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any]) ?? [:]
    }

    private static func area(of props: [CFString: Any]) -> Int {
        (int(props[kCGImagePropertyPixelWidth]) ?? 0) * (int(props[kCGImagePropertyPixelHeight]) ?? 0)
    }

    private static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let number as Double: return number
        case let text as String: return Double(text)
        default: return nil
        }
    }

    private static func int(_ value: Any?) -> Int? {
        guard let d = double(value), d.isFinite else { return nil }
        return Int(d.rounded())
    }

    private static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

extension CaptureMetadata {
    /// Sony ILCE-6700 (a6700) detection, used to pick default presets and decode hints.
    var isSonyA6700: Bool {
        cameraModel?.uppercased().contains("ILCE-6700") == true
    }
}

// MARK: - Folder scanner

/// Walks a security-scoped folder and turns supported files into `PhotoAsset`s.
/// RAW+JPEG pairs are kept as two separate assets.
enum FolderScanner {

    /// Synchronous scan. Run inside `Task.detached` (or use the async wrappers).
    /// The caller must already hold security-scoped access to `root`.
    static func scan(root: URL,
                     folderID: UUID,
                     includeSubfolders: Bool = true,
                     readMetadata: Bool = true,
                     progress: (@Sendable (Int) -> Void)? = nil) throws -> [PhotoAsset] {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !includeSubfolders { options.insert(.skipsSubdirectoryDescendants) }

        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: keys, options: options) else {
            throw MetadataParseError.cannotOpenFile(root.lastPathComponent)
        }

        let rootPath = root.resolvingSymlinksInPath().path
        var assets: [PhotoAsset] = []

        for case let fileURL as URL in enumerator {
            try Task.checkCancellation()

            guard PhotoFileKind(fileExtension: fileURL.pathExtension).isSupported else { continue }
            let values = try? fileURL.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }

            let fullPath = fileURL.resolvingSymlinksInPath().path
            guard fullPath.hasPrefix(rootPath) else { continue }
            var relative = String(fullPath.dropFirst(rootPath.count))
            while relative.hasPrefix("/") { relative.removeFirst() }
            guard !relative.isEmpty else { continue }

            let metadata = readMetadata ? (try? SonyEXIFParser.parse(url: fileURL)) : nil
            assets.append(PhotoAsset(
                folderID: folderID,
                relativePath: relative,
                fileSize: Int64(values?.fileSize ?? 0),
                fileModificationDate: values?.contentModificationDate,
                metadata: metadata
            ))
            if assets.count % 25 == 0 { progress?(assets.count) }
        }
        progress?(assets.count)

        assets.sort { a, b in
            switch (a.captureDate, b.captureDate) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
            }
        }
        return assets
    }

    /// Async scan of an already-accessible root URL, cancellation-aware.
    static func scanAsync(root: URL,
                          folderID: UUID,
                          includeSubfolders: Bool = true,
                          readMetadata: Bool = true,
                          progress: (@Sendable (Int) -> Void)? = nil) async throws -> [PhotoAsset] {
        let task = Task.detached(priority: .userInitiated) {
            try scan(root: root, folderID: folderID, includeSubfolders: includeSubfolders,
                     readMetadata: readMetadata, progress: progress)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Opens the folder's security-scoped bookmark, scans it, and closes access.
    static func scan(folder: CatalogFolder,
                     includeSubfolders: Bool = true,
                     readMetadata: Bool = true,
                     progress: (@Sendable (Int) -> Void)? = nil) async throws -> [PhotoAsset] {
        try await folder.withAccessAsync { root in
            try await scanAsync(root: root, folderID: folder.id, includeSubfolders: includeSubfolders,
                                readMetadata: readMetadata, progress: progress)
        }
    }
}
