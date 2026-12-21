//
//  CatalogIndex.swift
//  LrPad — Phase 2
//
//  In-memory SwiftData index for fast filtering (rating, flag, label, ISO, lens,
//  text, folder, edited). It is a cache: the JSON sidecars and the folder scan are
//  the source of truth, so the store is rebuilt on every launch and never persisted.
//
//  ISO is stored as Int (0 = unknown) and lens as String ("" = unknown), because
//  #Predicate compares plain values more reliably than optionals.
//

import Foundation
import SwiftData

// MARK: - Index record

@Model
final class PhotoIndexRecord {
    @Attribute(.unique) var assetID: UUID
    var folderID: UUID
    var fileName: String
    var rating: Int
    var pickFlagRaw: Int
    var colorLabelRaw: Int
    var iso: Int
    var lensModel: String
    var captureDate: Date?
    var hasEdits: Bool

    init(asset: PhotoAsset) {
        self.assetID = asset.id
        self.folderID = asset.folderID
        self.fileName = asset.fileName
        self.rating = asset.userState.rating
        self.pickFlagRaw = asset.userState.pickFlag.rawValue
        self.colorLabelRaw = asset.userState.colorLabel.rawValue
        self.iso = asset.metadata?.iso ?? 0
        self.lensModel = asset.metadata?.lensModel ?? ""
        self.captureDate = asset.metadata?.captureDate
        self.hasEdits = asset.hasEdits
    }

    func update(from asset: PhotoAsset) {
        folderID = asset.folderID
        fileName = asset.fileName
        rating = asset.userState.rating
        pickFlagRaw = asset.userState.pickFlag.rawValue
        colorLabelRaw = asset.userState.colorLabel.rawValue
        iso = asset.metadata?.iso ?? 0
        lensModel = asset.metadata?.lensModel ?? ""
        captureDate = asset.metadata?.captureDate
        hasEdits = asset.hasEdits
    }
}

// MARK: - Filter

struct PhotoFilter: Sendable, Equatable {
    /// Minimum star rating (0...5). `nil` = any.
    var minRating: Int?
    /// `nil` = any flag.
    var pickFlag: PickFlag?
    /// `nil` = any label.
    var colorLabel: ColorLabel?
    /// Inclusive ISO range. `nil` = any.
    var isoRange: ClosedRange<Int>?
    /// Case-insensitive substring of the lens model. `nil` or empty = any.
    var lensModel: String?
    /// Case-insensitive substring of the file name. `nil` or empty = any.
    var text: String?
    /// `nil` = any folder.
    var folderID: UUID?
    var editedOnly: Bool = false

    static let all = PhotoFilter()

    var isEmpty: Bool { self == PhotoFilter.all }
}

// MARK: - Index

@MainActor
final class CatalogIndex {

    let container: ModelContainer
    private var context: ModelContext { container.mainContext }

    init() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        self.container = try ModelContainer(for: PhotoIndexRecord.self, configurations: configuration)
    }

    // MARK: Counts

    func count() throws -> Int {
        try context.fetchCount(FetchDescriptor<PhotoIndexRecord>())
    }

    func count(folderID: UUID) throws -> Int {
        let descriptor = FetchDescriptor<PhotoIndexRecord>(
            predicate: #Predicate<PhotoIndexRecord> { $0.folderID == folderID })
        return try context.fetchCount(descriptor)
    }

    // MARK: Writes

    /// Replaces the index contents with `assets`. Existing records are updated in
    /// place, new ones inserted, and records no longer present are deleted.
    func rebuild(from assets: [PhotoAsset]) throws {
        let existing = try context.fetch(FetchDescriptor<PhotoIndexRecord>())
        var byID: [UUID: PhotoIndexRecord] = [:]
        for record in existing { byID[record.assetID] = record }

        let incoming = Set(assets.map(\.id))
        for asset in assets {
            if let record = byID[asset.id] {
                record.update(from: asset)
            } else {
                context.insert(PhotoIndexRecord(asset: asset))
            }
        }
        for record in existing where !incoming.contains(record.assetID) {
            context.delete(record)
        }
        try context.save()
    }

    /// Inserts or updates one asset.
    func upsert(_ asset: PhotoAsset) throws {
        if let record = try record(for: asset.id) {
            record.update(from: asset)
        } else {
            context.insert(PhotoIndexRecord(asset: asset))
        }
        try context.save()
    }

    /// Removes records for the given asset IDs (for example after a folder is removed).
    func remove(assetIDs: [UUID]) throws {
        guard !assetIDs.isEmpty else { return }
        let ids = Set(assetIDs)
        let descriptor = FetchDescriptor<PhotoIndexRecord>()
        for record in try context.fetch(descriptor) where ids.contains(record.assetID) {
            context.delete(record)
        }
        try context.save()
    }

    func removeAll() throws {
        try context.delete(model: PhotoIndexRecord.self)
        try context.save()
    }

    // MARK: Reads

    func record(for assetID: UUID) throws -> PhotoIndexRecord? {
        var descriptor = FetchDescriptor<PhotoIndexRecord>(
            predicate: #Predicate<PhotoIndexRecord> { $0.assetID == assetID })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// Asset IDs matching `filter`, sorted by capture date (undated last), then file name.
    func matchingAssetIDs(_ filter: PhotoFilter) throws -> [UUID] {
        let minRating = filter.minRating ?? 0

        let anyFolder = filter.folderID == nil
        let folder = filter.folderID ?? UUID()

        let anyFlag = filter.pickFlag == nil
        let flagRaw = filter.pickFlag?.rawValue ?? 0

        let anyLabel = filter.colorLabel == nil
        let labelRaw = filter.colorLabel?.rawValue ?? 0

        let isoLow = filter.isoRange?.lowerBound ?? 0
        let isoHigh = filter.isoRange?.upperBound ?? Int.max

        let lens = (filter.lensModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let anyLens = lens.isEmpty

        let text = (filter.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let anyText = text.isEmpty

        let editedOnly = filter.editedOnly

        let predicate = #Predicate<PhotoIndexRecord> { record in
            (anyFolder || record.folderID == folder)
                && record.rating >= minRating
                && (anyFlag || record.pickFlagRaw == flagRaw)
                && (anyLabel || record.colorLabelRaw == labelRaw)
                && record.iso >= isoLow
                && record.iso <= isoHigh
                && (anyLens || record.lensModel.localizedStandardContains(lens))
                && (anyText || record.fileName.localizedStandardContains(text))
                && (!editedOnly || record.hasEdits)
        }

        let descriptor = FetchDescriptor<PhotoIndexRecord>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.captureDate), SortDescriptor(\.fileName)]
        )
        return try context.fetch(descriptor).map(\.assetID)
    }
}
