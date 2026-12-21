//
//  MetalRenderPipeline.swift
//  LrPad — Phase 4
//
//  1. DevelopFilterChain — turns (base image + EditState) into a lazy Core Image
//     graph. Used by the live loupe and by batch export.
//  2. DevelopRenderer     — MTKView delegate (rgba16Float, extended linear
//     Display P3 working space) with fit / 100% / 200% zoom, pan, before/after.
//
//  Conventions
//  • Base images are linear, oriented, origin-normalised to (0, 0).
//  • Normalised coordinates in EditState use a TOP-LEFT origin; Core Image uses
//    bottom-left, so every conversion flips y.
//  • Geometry order: quarter turns -> straighten about the canvas centre ->
//    crop rect (normalised to that canvas).
//

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import MetalKit
import QuartzCore

// MARK: - Chain options

struct ChainOptions: Sendable {
    enum Geometry: Sendable {
        /// Quarter turns, straighten and crop applied (normal view / export).
        case cropped
        /// Quarter turns and straighten applied, crop not applied (crop editing).
        case fullCanvas
        /// No geometry at all (the "before" image).
        case none
    }

    /// Render scale of `base` relative to full resolution; fixed-pixel radii scale with it.
    var renderScale: Double = 1
    /// True for non-RAW sources: exposure / white balance are applied in the chain.
    var appliesExposureAndWB = false
    var asShotWhiteBalance = AsShotWhiteBalance(temperature: 5500, tint: 0)
    var geometry: Geometry = .cropped
    var lutDimension = 33
}

// MARK: - Filter chain

final class DevelopFilterChain: @unchecked Sendable {

    private struct LUTKey: Hashable {
        var settings: ColorLUTSettings
        var dimension: Int
    }

    private let lock = NSLock()
    private var lutCache: [LUTKey: Data] = [:]
    private var lutOrder: [LUTKey] = []

    init() {}

    func process(base: CIImage, edit: EditState, options: ChainOptions) -> CIImage {
        var image = Self.normalized(base)
        let scale = max(options.renderScale, 0.05)

        // 1. Exposure & white balance (only when the decoder did not apply them).
        if options.appliesExposureAndWB {
            if abs(edit.basic.exposure) > 0.0001 {
                image = Self.ev(image, edit.basic.exposure)
            }
            let wb = edit.basic.whiteBalance
            if !wb.isAsShot {
                let filter = CIFilter.temperatureAndTint()
                filter.inputImage = image
                filter.neutral = CIVector(x: wb.temperature ?? options.asShotWhiteBalance.temperature,
                                         y: wb.tint ?? options.asShotWhiteBalance.tint)
                filter.targetNeutral = CIVector(x: options.asShotWhiteBalance.temperature,
                                               y: options.asShotWhiteBalance.tint)
                image = filter.outputImage ?? image
            }
        }

        // 2. Tone / colour LUT (contrast … HSL, B&W).
        image = applyLUT(image, ColorLUTSettings(edit: edit), dimension: options.lutDimension)

        // 3. Texture & clarity (relative radii so previews match full-size renders).
        let longEdge = Double(max(image.extent.width, image.extent.height))
        image = localContrast(image, amount: edit.basic.texture, radius: max(1, longEdge * 0.002))
        image = localContrast(image, amount: edit.basic.clarity, radius: max(2, longEdge * 0.012))

        // 4. Noise reduction.
        image = noiseReduction(image, detail: edit.detail, scale: scale)

        // 5. Sharpening.
        image = sharpen(image, detail: edit.detail, scale: scale)

        // 6. Spot removal and local masks.
        if options.geometry != .none {
            image = applyHealSpots(edit.healSpots, to: image)
            image = applyMasks(edit.masks, to: image, scale: scale)
        }

        // 7. Geometry.
        if options.geometry != .none {
            image = applyGeometry(image, crop: edit.crop, cropped: options.geometry == .cropped)
        }

        // 8. Post-crop vignette.
        if options.geometry == .cropped {
            image = applyVignette(image, effects: edit.lensEffects)
        }
        return image
    }

    // MARK: Colour LUT

    private func lutData(_ settings: ColorLUTSettings, dimension: Int) -> Data {
        let key = LUTKey(settings: settings, dimension: dimension)
        if let cached = lock.withLock({ lutCache[key] }) { return cached }
        let data = ColorLUTBuilder.build(settings, dimension: dimension)
        lock.withLock {
            if lutCache[key] == nil {
                lutCache[key] = data
                lutOrder.append(key)
                while lutOrder.count > 12 {
                    lutCache[lutOrder.removeFirst()] = nil
                }
            }
        }
        return data
    }

    private func applyLUT(_ image: CIImage, _ settings: ColorLUTSettings, dimension: Int) -> CIImage {
        guard !settings.isIdentity else { return image }
        return image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": Float(dimension),
            "inputCubeData": lutData(settings, dimension: dimension),
            "inputColorSpace": ColorLUTBuilder.lutColorSpace,
            "inputExtrapolate": true
        ])
    }

    // MARK: Spatial effects

    /// Positive = unsharp mask, negative = blend toward a blurred copy.
    private func localContrast(_ image: CIImage, amount: Double, radius: Double) -> CIImage {
        guard amount != 0 else { return image }
        let extent = image.extent
        if amount > 0 {
            return image.applyingFilter("CIUnsharpMask", parameters: [
                "inputRadius": radius,
                "inputIntensity": amount / 100 * 0.9
            ]).cropped(to: extent)
        }
        let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: radius * 0.5).cropped(to: extent)
        return image.applyingFilter("CIDissolveTransition", parameters: [
            "inputTargetImage": blurred,
            "inputTime": min(-amount / 100 * 0.7, 0.7)
        ])
    }

    private func noiseReduction(_ image: CIImage, detail: DetailAdjustments, scale: Double) -> CIImage {
        var result = image
        let extent = image.extent
        if detail.noiseLuminance > 0 {
            result = result.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": detail.noiseLuminance / 100 * 0.06,
                "inputSharpness": 0.4
            ])
        }
        if detail.noiseColor > 0 {
            // Luminance of the original + hue/saturation of a blurred copy.
            let sigma = max(0.3, detail.noiseColor / 100 * 6 * scale)
            let blurred = result.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
            result = result.applyingFilter("CILuminosityBlendMode", parameters: [
                "inputBackgroundImage": blurred
            ])
        }
        return result
    }

    private func sharpen(_ image: CIImage, detail: DetailAdjustments, scale: Double) -> CIImage {
        guard detail.sharpenAmount > 0 else { return image }
        let extent = image.extent
        let radius = max(0.4, detail.sharpenRadius * scale)
        var sharp = image.applyingFilter("CIUnsharpMask", parameters: [
            "inputRadius": radius,
            "inputIntensity": detail.sharpenAmount / 100
        ])
        let detailAmount = detail.sharpenDetail / 100 * min(detail.sharpenAmount / 100, 1)
        if detailAmount > 0.01 {
            sharp = sharp.applyingFilter("CISharpenLuminance", parameters: [
                "inputSharpness": detailAmount,
                "inputRadius": radius * 1.2
            ])
        }
        sharp = sharp.cropped(to: extent)

        guard detail.sharpenMasking > 0 else { return sharp }
        // Edge mask: flat areas are protected as Masking approaches 100.
        let edges = image.applyingFilter("CIEdges", parameters: ["inputIntensity": 4.0])
        let gray = CIVector(x: 0.33, y: 0.33, z: 0.33, w: 0)
        let mask = edges
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": gray, "inputGVector": gray, "inputBVector": gray,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: -detail.sharpenMasking / 100 * 1.2,
                                            y: -detail.sharpenMasking / 100 * 1.2,
                                            z: -detail.sharpenMasking / 100 * 1.2, w: 0)
            ])
            .applyingFilter("CIColorClamp")
            .cropped(to: extent)
        return sharp.applyingFilter("CIBlendWithMask", parameters: [
            "inputBackgroundImage": image,
            "inputMaskImage": mask
        ])
    }

    // MARK: Heal / clone spots

    /// Heal and clone both copy a feathered patch from the source point.
    private func applyHealSpots(_ spots: [HealSpot], to image: CIImage) -> CIImage {
        guard !spots.isEmpty else { return image }
        let extent = image.extent
        let short = min(extent.width, extent.height)
        var result = image
        for spot in spots {
            let target = Self.point(spot.target, in: extent)
            let source = Self.point(spot.source, in: extent)
            let radius = max(2, spot.radius * short)
            let patch = result.transformed(by: CGAffineTransform(translationX: target.x - source.x,
                                                                 y: target.y - source.y))
            let inner = radius * (1 - 0.95 * spot.feather / 100)
            let mask = Self.radialGradient(center: target, inner: inner, outer: radius,
                                           insideLevel: spot.opacity / 100, outsideLevel: 0)
                .cropped(to: extent)
            result = patch.applyingFilter("CIBlendWithMask", parameters: [
                "inputBackgroundImage": result,
                "inputMaskImage": mask
            ]).cropped(to: extent)
        }
        return result
    }

    // MARK: Local masks

    private func applyMasks(_ masks: [LocalMask], to image: CIImage, scale: Double) -> CIImage {
        var result = image
        let extent = image.extent
        for mask in masks where mask.isEnabled && !mask.adjustments.isNeutral {
            let adjusted = applyLocal(mask.adjustments, to: result)
            let gradient = Self.maskImage(mask, in: extent)
            result = adjusted.applyingFilter("CIBlendWithMask", parameters: [
                "inputBackgroundImage": result,
                "inputMaskImage": gradient
            ]).cropped(to: extent)
        }
        return result
    }

    private func applyLocal(_ a: LocalAdjustments, to image: CIImage) -> CIImage {
        var result = image
        if abs(a.exposure) > 0.0001 { result = Self.ev(result, a.exposure) }
        result = applyLUT(result, ColorLUTSettings(local: a), dimension: 17)
        let longEdge = Double(max(image.extent.width, image.extent.height))
        result = localContrast(result, amount: a.texture, radius: max(1, longEdge * 0.002))
        result = localContrast(result, amount: a.clarity, radius: max(2, longEdge * 0.012))
        return result
    }

    private static func maskImage(_ mask: LocalMask, in extent: CGRect) -> CIImage {
        let center = point(mask.center, in: extent)
        let insideLevel: Double = mask.invert ? 0 : 1
        let outsideLevel: Double = mask.invert ? 1 : 0

        switch mask.kind {
        case .radialGradient:
            // Unit-ish circle (radius 100) scaled to the ellipse, then rotated into place.
            let rx = max(1, mask.radiusX * extent.width)
            let ry = max(1, mask.radiusY * extent.height)
            let inner = 100 * (1 - 0.95 * mask.feather / 100)
            let transform = CGAffineTransform(scaleX: rx / 100, y: ry / 100)
                .concatenating(CGAffineTransform(rotationAngle: -mask.angle * .pi / 180))
                .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
            return radialGradient(center: .zero, inner: inner, outer: 100,
                                  insideLevel: insideLevel, outsideLevel: outsideLevel)
                .transformed(by: transform)
                .cropped(to: extent)
        case .linearGradient:
            let radians = -mask.angle * .pi / 180
            let direction = CGPoint(x: cos(radians), y: sin(radians))
            let half = max(1, mask.radiusY * extent.height * (0.2 + 1.6 * mask.feather / 100))
            let filter = CIFilter.linearGradient()
            filter.point0 = CGPoint(x: center.x - direction.x * half, y: center.y - direction.y * half)
            filter.point1 = CGPoint(x: center.x + direction.x * half, y: center.y + direction.y * half)
            filter.color0 = linearGray(insideLevel)
            filter.color1 = linearGray(outsideLevel)
            return (filter.outputImage ?? CIImage(color: linearGray(0))).cropped(to: extent)
        }
    }

    // MARK: Geometry

    private func applyGeometry(_ image: CIImage, crop: CropSettings, cropped: Bool) -> CIImage {
        var result = image
        let turns = ((crop.quarterTurns % 4) + 4) % 4
        if turns != 0 {
            result = Self.normalized(result.transformed(
                by: CGAffineTransform(rotationAngle: -CGFloat(turns) * .pi / 2)))
        }

        let canvas = result.extent
        if abs(crop.angle) > 0.001 {
            let center = CGPoint(x: canvas.midX, y: canvas.midY)
            let transform = CGAffineTransform(translationX: -center.x, y: -center.y)
                .concatenating(CGAffineTransform(rotationAngle: -crop.angle * .pi / 180))
                .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
            result = result.transformed(by: transform).cropped(to: canvas)
        }

        if cropped && crop.rect != .full {
            let rect = CGRect(x: canvas.minX + crop.rect.x * canvas.width,
                              y: canvas.minY + (1 - crop.rect.y - crop.rect.height) * canvas.height,
                              width: crop.rect.width * canvas.width,
                              height: crop.rect.height * canvas.height)
            let clipped = rect.intersection(canvas)
            if !clipped.isNull, clipped.width >= 1, clipped.height >= 1 {
                result = Self.normalized(result.cropped(to: clipped))
            }
        }
        return result
    }

    // MARK: Vignette

    private func applyVignette(_ image: CIImage, effects: LensEffects) -> CIImage {
        guard effects.vignetteAmount != 0 else { return image }
        let extent = image.extent
        let center = CGPoint(x: extent.midX, y: extent.midY)
        let half = hypot(extent.width, extent.height) / 2
        let inner = half * (0.15 + 0.80 * effects.vignetteMidpoint / 100)
        let outer = inner + half * (0.05 + 0.95 * effects.vignetteFeather / 100) * 0.9
        let mask = Self.radialGradient(center: center, inner: inner, outer: outer,
                                       insideLevel: 0, outsideLevel: 1).cropped(to: extent)
        let adjusted = Self.ev(image, effects.vignetteAmount / 100 * 2.5)
        return adjusted.applyingFilter("CIBlendWithMask", parameters: [
            "inputBackgroundImage": image,
            "inputMaskImage": mask
        ])
    }

    // MARK: Helpers

    static func normalized(_ image: CIImage) -> CIImage {
        let extent = image.extent
        guard extent.minX != 0 || extent.minY != 0 else { return image }
        return image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }

    private static func ev(_ image: CIImage, _ value: Double) -> CIImage {
        image.applyingFilter("CIExposureAdjust", parameters: ["inputEV": value])
    }

    /// Normalised (top-left origin) point -> Core Image point.
    private static func point(_ p: NormalizedPoint, in extent: CGRect) -> CGPoint {
        CGPoint(x: extent.minX + p.x * extent.width, y: extent.minY + (1 - p.y) * extent.height)
    }

    /// Gray expressed directly in the working space so mask levels are not colour-managed.
    private static func linearGray(_ level: Double) -> CIColor {
        let v = min(max(level, 0), 1)
        return CIColor(red: v, green: v, blue: v, alpha: 1, colorSpace: DenoiseColorSpace.workingLinear)
            ?? CIColor(red: v, green: v, blue: v)
    }

    private static func radialGradient(center: CGPoint, inner: Double, outer: Double,
                                       insideLevel: Double, outsideLevel: Double) -> CIImage {
        let filter = CIFilter.radialGradient()
        filter.center = center
        filter.radius0 = Float(max(inner, 0))
        filter.radius1 = Float(max(outer, inner + 0.5))
        filter.color0 = linearGray(insideLevel)
        filter.color1 = linearGray(outsideLevel)
        return filter.outputImage ?? CIImage(color: linearGray(outsideLevel))
    }
}

// MARK: - View state

enum ZoomMode: Equatable, Sendable { case fit, oneToOne, twoToOne }

enum CompareMode: Equatable, Sendable {
    case off
    /// Backslash toggle: show the unedited image.
    case before
    /// Before | After split; `position` is 0...1 across the view.
    case split(position: Double)
}

struct LoupeViewState: Equatable, Sendable {
    var mode: ZoomMode = .fit
    /// Pinch multiplier on top of `mode`.
    var pinchScale: Double = 1
    /// Pan in drawable pixels; positive y moves the image down on screen.
    var pan: CGPoint = .zero

    /// Scale from processed-image pixels to drawable pixels.
    func scale(fit: Double, renderScale: Double) -> Double {
        let base: Double
        switch mode {
        case .fit: base = fit
        case .oneToOne: base = 1 / max(renderScale, 0.01)
        case .twoToOne: base = 2 / max(renderScale, 0.01)
        }
        return base * pinchScale
    }
}

// MARK: - MTKView renderer

@MainActor
final class DevelopRenderer: NSObject, MTKViewDelegate {

    let device: MTLDevice
    let ciContext: CIContext

    private let queue: MTLCommandQueue
    private let chain = DevelopFilterChain()
    private weak var view: MTKView?

    private var session: (any RAWDecodeSession)?
    private var edit = EditState()
    private var before: CIImage?

    private(set) var processedImage: CIImage?
    private(set) var lastError: String?

    /// Called after the processed image changes (histogram hook).
    var onProcessedImageChanged: (() -> Void)?

    var viewState = LoupeViewState() {
        didSet { if viewState != oldValue { requestDraw() } }
    }
    var compare: CompareMode = .off {
        didSet { if compare != oldValue { update(edit: edit) } }
    }
    /// While true the crop is not applied so the overlay can edit it.
    var isCropEditing = false {
        didSet { if isCropEditing != oldValue { update(edit: edit) } }
    }

    init?(view: MTKView) {
        guard let device = view.device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        self.ciContext = DevelopRenderer.makeContext(queue: queue)
        super.init()
        configure(view: view)
    }

    /// Metal-backed context with a half-float extended-linear working space.
    static func makeContext(queue: MTLCommandQueue) -> CIContext {
        CIContext(mtlCommandQueue: queue, options: [
            .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
            .workingColorSpace: DenoiseColorSpace.workingLinear,
            .cacheIntermediates: false
        ])
    }

    private func configure(view: MTKView) {
        self.view = view
        view.device = device
        view.colorPixelFormat = .rgba16Float
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = self
        if let layer = view.layer as? CAMetalLayer {
            layer.colorspace = DenoiseColorSpace.workingLinear
            layer.wantsExtendedDynamicRangeContent = true
        }
    }

    // MARK: Inputs

    func setSession(_ newSession: (any RAWDecodeSession)?, edit newEdit: EditState) {
        session = newSession
        viewState = LoupeViewState()
        update(edit: newEdit)
    }

    func update(edit newEdit: EditState) {
        edit = newEdit
        guard let session else {
            processedImage = nil
            before = nil
            onProcessedImageChanged?()
            requestDraw()
            return
        }
        do {
            let rawControlled = session.supportsRAWParameters
            var options = ChainOptions()
            options.renderScale = session.renderScale
            options.appliesExposureAndWB = !rawControlled
            options.asShotWhiteBalance = session.asShotWhiteBalance
            options.geometry = isCropEditing ? .fullCanvas : .cropped

            let parameters = rawControlled ? RAWDecodeParameters(from: newEdit) : RAWDecodeParameters()
            processedImage = chain.process(base: try session.render(parameters: parameters),
                                           edit: newEdit, options: options)

            if compare != .off {
                var beforeOptions = options
                beforeOptions.appliesExposureAndWB = !rawControlled
                beforeOptions.geometry = .none
                before = chain.process(base: try session.render(parameters: RAWDecodeParameters()),
                                       edit: EditState(), options: beforeOptions)
            } else {
                before = nil
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        onProcessedImageChanged?()
        requestDraw()
    }

    func requestDraw() {
        view?.setNeedsDisplay()
    }

    // MARK: Geometry for overlays

    /// Processed-image size in pixels (crop overlay and zoom UI use this).
    var imageSize: CGSize { processedImage?.extent.size ?? .zero }

    func fitScale(viewSize: CGSize) -> Double {
        let size = imageSize
        guard size.width > 0, size.height > 0, viewSize.width > 0, viewSize.height > 0 else { return 1 }
        return min(Double(viewSize.width / size.width), Double(viewSize.height / size.height))
    }

    func displayScale(viewSize: CGSize) -> Double {
        viewState.scale(fit: fitScale(viewSize: viewSize), renderScale: session?.renderScale ?? 1)
    }

    /// Maps processed-image coordinates (origin bottom-left) to drawable coordinates
    /// (origin bottom-left, pixels).
    func displayTransform(viewSize: CGSize) -> CGAffineTransform {
        let size = imageSize
        let scale = CGFloat(displayScale(viewSize: viewSize))
        let tx = (viewSize.width - size.width * scale) / 2 + viewState.pan.x
        let ty = (viewSize.height - size.height * scale) / 2 - viewState.pan.y
        return CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(translationX: tx, y: ty))
    }

    // MARK: MTKViewDelegate

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        MainActor.assumeIsolated { self.requestDraw() }
    }

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { self.drawFrame(in: view) }
    }

    private static var backgroundColor: CIColor {
        CIColor(red: 30.0 / 255, green: 30.0 / 255, blue: 30.0 / 255)   // #1E1E1E
    }

    private func place(_ image: CIImage, viewSize: CGSize) -> CIImage {
        let transform = displayTransform(viewSize: viewSize)
        let bounds = CGRect(origin: .zero, size: viewSize)
        if transform.a < 1 {
            return image.transformed(by: transform, highQualityDownsample: true).cropped(to: bounds)
        }
        return image.transformed(by: transform).cropped(to: bounds)
    }

    private func composedImage(viewSize: CGSize) -> CIImage {
        let bounds = CGRect(origin: .zero, size: viewSize)
        let background = CIImage(color: Self.backgroundColor).cropped(to: bounds)
        guard let after = processedImage else { return background }

        switch compare {
        case .off:
            return place(after, viewSize: viewSize).composited(over: background)
        case .before:
            return place(before ?? after, viewSize: viewSize).composited(over: background)
        case .split(let position):
            let splitX = (viewSize.width * CGFloat(min(max(position, 0), 1))).rounded()
            let left = place(before ?? after, viewSize: viewSize)
                .cropped(to: CGRect(x: 0, y: 0, width: splitX, height: viewSize.height))
            let right = place(after, viewSize: viewSize)
                .cropped(to: CGRect(x: splitX, y: 0, width: viewSize.width - splitX, height: viewSize.height))
            let divider = CIImage(color: CIColor(red: 1, green: 1, blue: 1))
                .cropped(to: CGRect(x: splitX - 1, y: 0, width: 2, height: viewSize.height))
            return divider.composited(over: left.composited(over: right.composited(over: background)))
        }
    }

    private func drawFrame(in view: MTKView) {
        let size = view.drawableSize
        guard size.width >= 1, size.height >= 1,
              let drawable = view.currentDrawable,
              let commandBuffer = queue.makeCommandBuffer() else { return }

        let image = composedImage(viewSize: size)
        let destination = CIRenderDestination(width: Int(size.width), height: Int(size.height),
                                              pixelFormat: view.colorPixelFormat,
                                              commandBuffer: commandBuffer,
                                              mtlTextureProvider: { drawable.texture })
        destination.colorSpace = DenoiseColorSpace.workingLinear
        do {
            _ = try ciContext.startTask(toRender: image,
                                        from: CGRect(origin: .zero, size: size),
                                        to: destination, at: .zero)
        } catch {
            lastError = error.localizedDescription
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
