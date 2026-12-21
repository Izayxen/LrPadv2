//
//  RAWDecodeEngine.swift
//  LrPad — Phase 3
//
//  Decoder abstraction for RAW / JPEG / HEIF:
//    1. CIRAWDecoder   — CIRAWFilter (hardware accelerated, primary)
//    2. LibRawDecoder  — fallback; works once a `LibRawBridging` implementation
//                        (C++ interop / Swift package) is supplied
//    3. ImageIODecoder — JPEG / HEIF / TIFF / PNG
//
//  A decode *session* keeps the file open so the render pipeline can change
//  exposure / white balance cheaply without re-reading the file.
//

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

// MARK: - Errors

enum RAWDecodeError: Error, LocalizedError {
    case filterCreationFailed(String)
    case outputUnavailable(String)
    case libRawUnavailable
    case invalidBitmap
    case previewUnavailable(String)
    case allDecodersFailed(file: String, reasons: [String])

    var errorDescription: String? {
        switch self {
        case .filterCreationFailed(let name):
            return "\(name) could not be opened by CIRAWFilter."
        case .outputUnavailable(let name):
            return "\(name) produced no image."
        case .libRawUnavailable:
            return "LibRaw is not linked into this build."
        case .invalidBitmap:
            return "The LibRaw bitmap has invalid dimensions or data."
        case .previewUnavailable(let name):
            return "No embedded preview in \(name)."
        case .allDecodersFailed(let file, let reasons):
            let detail = reasons.isEmpty ? "no decoder accepts this file type" : reasons.joined(separator: "; ")
            return "Could not decode \(file): \(detail)."
        }
    }
}

// MARK: - Options & parameters

struct DecodeOptions: Sendable, Equatable {
    enum Quality: Sendable { case preview, full }

    var quality: Quality = .full
    /// Caps the rendered long edge (pixels). `nil` = full resolution.
    var maxLongEdge: Int?
}

enum BaseTone: Sendable {
    /// Apple's default filmic base curve (looks close to a camera JPEG).
    case appleDefault
    /// Scene-referred linear output with no boost. Used for AI denoise stacks.
    case linear
}

/// Decoder-level parameters. For RAW sessions exposure and white balance are
/// applied inside the decoder (before highlight clipping), so the Develop
/// pipeline must NOT apply them a second time when `supportsRAWParameters` is true.
struct RAWDecodeParameters: Sendable, Equatable {
    var exposureEV: Double = 0
    /// Kelvin; `nil` = As Shot.
    var temperature: Double?
    var tint: Double?
    /// Camera-embedded lens correction (mapped from the CA toggle when supported).
    var applyLensCorrection: Bool = false
    var baseTone: BaseTone = .appleDefault
}

extension RAWDecodeParameters {
    init(from edit: EditState) {
        self.init()
        exposureEV = edit.basic.exposure
        temperature = edit.basic.whiteBalance.temperature
        tint = edit.basic.whiteBalance.tint
        applyLensCorrection = edit.lensEffects.removeChromaticAberration
    }
}

struct AsShotWhiteBalance: Sendable, Equatable {
    var temperature: Double
    var tint: Double
}

// MARK: - Protocols

protocol RAWDecodeSession: AnyObject, Sendable {
    var decoderIdentifier: String { get }
    /// True when `render(parameters:)` honours exposure / white balance itself.
    var supportsRAWParameters: Bool { get }
    /// Camera white balance. Placeholder (5500 K / 0) for non-RAW files.
    var asShotWhiteBalance: AsShotWhiteBalance { get }
    /// Oriented full-resolution size in pixels.
    var fullPixelSize: CGSize { get }
    /// Scale of rendered images relative to `fullPixelSize` (1 = full resolution).
    var renderScale: Double { get }
    /// Linear, oriented image. Evaluated lazily by Core Image.
    func render(parameters: RAWDecodeParameters) throws -> CIImage
}

protocol RAWDecoderProtocol: Sendable {
    var identifier: String { get }
    func canDecode(url: URL, kind: PhotoFileKind) -> Bool
    func openSession(url: URL, options: DecodeOptions) throws -> any RAWDecodeSession
}

// MARK: - Security-scoped access

/// Keeps a folder's security scope open for as long as the object is alive.
final class SecurityScopedAccess: @unchecked Sendable {
    let url: URL
    private let started: Bool

    init(url: URL) {
        self.url = url
        self.started = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if started { url.stopAccessingSecurityScopedResource() }
    }
}

/// Wraps a session so the folder scope stays open while images are still rendered.
final class ScopedDecodeSession: RAWDecodeSession {
    private let inner: any RAWDecodeSession
    private let access: SecurityScopedAccess

    init(inner: any RAWDecodeSession, access: SecurityScopedAccess) {
        self.inner = inner
        self.access = access
    }

    var decoderIdentifier: String { inner.decoderIdentifier }
    var supportsRAWParameters: Bool { inner.supportsRAWParameters }
    var asShotWhiteBalance: AsShotWhiteBalance { inner.asShotWhiteBalance }
    var fullPixelSize: CGSize { inner.fullPixelSize }
    var renderScale: Double { inner.renderScale }

    func render(parameters: RAWDecodeParameters) throws -> CIImage {
        try inner.render(parameters: parameters)
    }
}

// MARK: - 1. CIRAWFilter

struct CIRAWDecoder: RAWDecoderProtocol {
    let identifier = "CIRAWFilter"

    func canDecode(url: URL, kind: PhotoFileKind) -> Bool { kind.isRAW }

    func openSession(url: URL, options: DecodeOptions) throws -> any RAWDecodeSession {
        guard let filter = CIRAWFilter(imageURL: url) else {
            throw RAWDecodeError.filterCreationFailed(url.lastPathComponent)
        }
        return try CIRAWDecodeSession(filter: filter, options: options)
    }
}

final class CIRAWDecodeSession: RAWDecodeSession, @unchecked Sendable {
    let decoderIdentifier = "CIRAWFilter"
    let supportsRAWParameters = true
    let asShotWhiteBalance: AsShotWhiteBalance
    let fullPixelSize: CGSize
    let renderScale: Double

    private let lock = NSLock()
    private let filter: CIRAWFilter
    private let defaultBoost: Float

    init(filter: CIRAWFilter, options: DecodeOptions) throws {
        let longEdge = max(filter.nativeSize.width, filter.nativeSize.height)
        var scale = 1.0
        if let cap = options.maxLongEdge, cap > 0, longEdge > CGFloat(cap) {
            scale = Double(cap) / Double(longEdge)
        }
        filter.scaleFactor = Float(scale)
        filter.isDraftModeEnabled = options.quality == .preview

        // Neutral baseline: our own pipeline owns noise reduction and sharpening.
        filter.luminanceNoiseReductionAmount = 0
        filter.colorNoiseReductionAmount = 0
        filter.sharpnessAmount = 0

        guard let probe = filter.outputImage,
              probe.extent.width.isFinite, probe.extent.height.isFinite,
              probe.extent.width >= 1, probe.extent.height >= 1 else {
            throw RAWDecodeError.outputUnavailable("CIRAWFilter")
        }

        self.filter = filter
        self.renderScale = scale
        self.fullPixelSize = CGSize(width: (probe.extent.width / scale).rounded(),
                                    height: (probe.extent.height / scale).rounded())
        self.asShotWhiteBalance = AsShotWhiteBalance(temperature: Double(filter.neutralTemperature),
                                                     tint: Double(filter.neutralTint))
        self.defaultBoost = filter.boostAmount
    }

    func render(parameters p: RAWDecodeParameters) throws -> CIImage {
        try lock.withLock { () throws -> CIImage in
            filter.exposure = Float(p.exposureEV)
            filter.neutralTemperature = Float(p.temperature ?? asShotWhiteBalance.temperature)
            filter.neutralTint = Float(p.tint ?? asShotWhiteBalance.tint)
            filter.boostAmount = p.baseTone == .linear ? 0 : defaultBoost
            if filter.isLensCorrectionSupported {
                filter.isLensCorrectionEnabled = p.applyLensCorrection
            }
            guard let image = filter.outputImage else {
                throw RAWDecodeError.outputUnavailable("CIRAWFilter")
            }
            return image
        }
    }
}

// MARK: - 2. LibRaw bridge

/// Linear camera-RGB bitmap produced by LibRaw (already white-balanced as shot,
/// demosaiced, upright, 16-bit interleaved RGBA, alpha = 65535, sRGB primaries).
struct LibRawBitmap: Sendable {
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var rgba16: Data
    var asShotTemperature: Double
    var asShotTint: Double
}

/// Implement with LibRaw (C++ interop or Swift package) and pass it to
/// `RAWDecodeEngine(libRawBridge:)`. Only used when CIRAWFilter fails.
protocol LibRawBridging: Sendable {
    /// `halfSize` maps to LibRaw's `half_size` (fast 2x downscaled demosaic).
    func decode(url: URL, halfSize: Bool) throws -> LibRawBitmap
}

struct LibRawDecoder: RAWDecoderProtocol {
    let identifier = "LibRaw"
    let bridge: (any LibRawBridging)?

    func canDecode(url: URL, kind: PhotoFileKind) -> Bool {
        bridge != nil && kind.isRAW
    }

    func openSession(url: URL, options: DecodeOptions) throws -> any RAWDecodeSession {
        guard let bridge else { throw RAWDecodeError.libRawUnavailable }
        let bitmap = try bridge.decode(url: url, halfSize: options.quality == .preview)
        return try LibRawDecodeSession(bitmap: bitmap, options: options)
    }
}

final class LibRawDecodeSession: RAWDecodeSession, @unchecked Sendable {
    let decoderIdentifier = "LibRaw"
    let supportsRAWParameters = true
    let asShotWhiteBalance: AsShotWhiteBalance
    let fullPixelSize: CGSize
    let renderScale: Double

    private let base: CIImage

    init(bitmap: LibRawBitmap, options: DecodeOptions) throws {
        guard bitmap.width > 0, bitmap.height > 0,
              bitmap.bytesPerRow >= bitmap.width * 8,
              bitmap.rgba16.count >= bitmap.bytesPerRow * bitmap.height,
              let linear = CGColorSpace(name: CGColorSpace.linearSRGB) else {
            throw RAWDecodeError.invalidBitmap
        }
        let source = CIImage(bitmapData: bitmap.rgba16,
                             bytesPerRow: bitmap.bytesPerRow,
                             size: CGSize(width: bitmap.width, height: bitmap.height),
                             format: .RGBA16,
                             colorSpace: linear)
        var scale = 1.0
        let longEdge = max(bitmap.width, bitmap.height)
        if let cap = options.maxLongEdge, cap > 0, longEdge > cap {
            scale = Double(cap) / Double(longEdge)
        }
        if scale < 1 {
            let resize = CIFilter.lanczosScaleTransform()
            resize.inputImage = source
            resize.scale = Float(scale)
            resize.aspectRatio = 1
            guard let scaled = resize.outputImage else { throw RAWDecodeError.invalidBitmap }
            self.base = scaled
        } else {
            self.base = source
        }
        self.renderScale = scale
        self.fullPixelSize = CGSize(width: bitmap.width, height: bitmap.height)
        self.asShotWhiteBalance = AsShotWhiteBalance(temperature: bitmap.asShotTemperature,
                                                     tint: bitmap.asShotTint)
    }

    /// White balance here is an approximation (Core Image temperature/tint adaption
    /// relative to the as-shot values), not LibRaw's own multipliers.
    func render(parameters p: RAWDecodeParameters) throws -> CIImage {
        var image = base
        if abs(p.exposureEV) > 0.0001 {
            let exposure = CIFilter.exposureAdjust()
            exposure.inputImage = image
            exposure.ev = Float(p.exposureEV)
            guard let out = exposure.outputImage else { throw RAWDecodeError.outputUnavailable("LibRaw") }
            image = out
        }
        if p.temperature != nil || p.tint != nil {
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = image
            wb.neutral = CIVector(x: p.temperature ?? asShotWhiteBalance.temperature,
                                 y: p.tint ?? asShotWhiteBalance.tint)
            wb.targetNeutral = CIVector(x: asShotWhiteBalance.temperature, y: asShotWhiteBalance.tint)
            guard let out = wb.outputImage else { throw RAWDecodeError.outputUnavailable("LibRaw") }
            image = out
        }
        return image
    }
}

// MARK: - 3. ImageIO (JPEG / HEIF / TIFF / PNG)

struct ImageIODecoder: RAWDecoderProtocol {
    let identifier = "ImageIO"

    func canDecode(url: URL, kind: PhotoFileKind) -> Bool {
        !kind.isRAW && kind.isSupported
    }

    func openSession(url: URL, options: DecodeOptions) throws -> any RAWDecodeSession {
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw RAWDecodeError.outputUnavailable(url.lastPathComponent)
        }
        return try ImageIODecodeSession(image: image, options: options)
    }
}

final class ImageIODecodeSession: RAWDecodeSession, @unchecked Sendable {
    let decoderIdentifier = "ImageIO"
    let supportsRAWParameters = false
    let asShotWhiteBalance = AsShotWhiteBalance(temperature: 5500, tint: 0)
    let fullPixelSize: CGSize
    let renderScale: Double

    private let image: CIImage

    init(image: CIImage, options: DecodeOptions) throws {
        let extent = image.extent
        guard extent.width.isFinite, extent.height.isFinite, extent.width >= 1, extent.height >= 1 else {
            throw RAWDecodeError.outputUnavailable("ImageIO")
        }
        var scale = 1.0
        let longEdge = max(extent.width, extent.height)
        if let cap = options.maxLongEdge, cap > 0, longEdge > CGFloat(cap) {
            scale = Double(cap) / Double(longEdge)
        }
        if scale < 1 {
            let resize = CIFilter.lanczosScaleTransform()
            resize.inputImage = image
            resize.scale = Float(scale)
            resize.aspectRatio = 1
            guard let scaled = resize.outputImage else { throw RAWDecodeError.outputUnavailable("ImageIO") }
            self.image = scaled
        } else {
            self.image = image
        }
        self.renderScale = scale
        self.fullPixelSize = extent.size
    }

    func render(parameters: RAWDecodeParameters) throws -> CIImage {
        image
    }
}

// MARK: - Engine

/// Picks the first decoder that can open a file, falling back automatically
/// (for example when a Sony Lossless Compressed ARW fails CIRAWFilter).
struct RAWDecodeEngine: Sendable {
    let decoders: [any RAWDecoderProtocol]

    init(libRawBridge: (any LibRawBridging)? = nil) {
        self.decoders = [CIRAWDecoder(), LibRawDecoder(bridge: libRawBridge), ImageIODecoder()]
    }

    init(decoders: [any RAWDecoderProtocol]) {
        self.decoders = decoders
    }

    /// Opens a session for a catalog asset; the folder's security scope stays open
    /// until the returned session (and every image rendered from it) is released.
    func openSession(for asset: PhotoAsset,
                     in folder: CatalogFolder,
                     options: DecodeOptions = DecodeOptions()) throws -> any RAWDecodeSession {
        let root = try folder.resolveURL().url
        let access = SecurityScopedAccess(url: root)
        let url = asset.fileURL(inFolderRoot: root)
        let session = try openSession(url: url, kind: asset.kind, options: options)
        return ScopedDecodeSession(inner: session, access: access)
    }

    func openSessionAsync(for asset: PhotoAsset,
                          in folder: CatalogFolder,
                          options: DecodeOptions = DecodeOptions()) async throws -> any RAWDecodeSession {
        let engine = self
        let task = Task.detached(priority: .userInitiated) {
            try engine.openSession(for: asset, in: folder, options: options)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Caller must already hold security-scoped access to `url`.
    func openSession(url: URL, kind: PhotoFileKind, options: DecodeOptions = DecodeOptions()) throws -> any RAWDecodeSession {
        var reasons: [String] = []
        for decoder in decoders where decoder.canDecode(url: url, kind: kind) {
            do {
                return try decoder.openSession(url: url, options: options)
            } catch {
                reasons.append("\(decoder.identifier): \(error.localizedDescription)")
            }
        }
        throw RAWDecodeError.allDecodersFailed(file: url.lastPathComponent, reasons: reasons)
    }

    // MARK: Embedded previews (filmstrip, instant loupe)

    /// Fast embedded-JPEG preview via ImageIO. No RAW demosaic happens unless the
    /// file has no embedded preview, in which case ImageIO generates one.
    static func embeddedPreview(url: URL, maxPixelSize: Int) throws -> CGImage {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            throw RAWDecodeError.previewUnavailable(url.lastPathComponent)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw RAWDecodeError.previewUnavailable(url.lastPathComponent)
        }
        return image
    }

    func embeddedPreview(for asset: PhotoAsset, in folder: CatalogFolder, maxPixelSize: Int) throws -> CGImage {
        try folder.withAccess { (root: URL) throws -> CGImage in
            try Self.embeddedPreview(url: asset.fileURL(inFolderRoot: root), maxPixelSize: maxPixelSize)
        }
    }
}
