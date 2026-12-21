//
//  AIDenoiseEngine.swift
//  LrPad — Phase 3
//
//  Non-destructive denoise "stack":
//    original RAW  ->  linear base render  ->  denoiser  ->  16-bit TIFF sidecar
//  The TIFF (`<fileName>.denoised.tif`) sits next to the RAW and is referenced by
//  `AIDenoiseRecord.outputFileName`. The original file is never modified.
//
//  Denoisers (`AIDenoiserProtocol`):
//    • MetalWaveletBilateralDenoiser — working fallback (à-trous wavelet soft
//      threshold + chroma bilateral), runs on the GPU with runtime-compiled MSL.
//    • CoreMLDenoiser — drop-in hook for a NAFNet / SwinIR `.mlpackage` that has
//      an image input and an image output (tiled inference with overlap).
//
//  Memory note: the Metal fallback keeps ~5 full-frame half-float textures
//  (about 1 GB at 26 MP). Prefer iPads with 8 GB or more.
//

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import CoreVideo
import Metal

// MARK: - Errors

enum AIDenoiseError: Error, LocalizedError {
    case metalUnavailable
    case shaderMissing(String)
    case pixelBufferFailed
    case textureCreationFailed
    case gpuFailed(String)
    case invalidImage
    case imageTooLarge(Int)
    case invalidConfiguration(String)
    case modelOutputMissing(String)
    case unexpectedModelOutput
    case encodeFailed
    case stackMissing(String)

    var errorDescription: String? {
        switch self {
        case .metalUnavailable: return "Metal is not available on this device."
        case .shaderMissing(let name): return "Metal function \(name) was not found."
        case .pixelBufferFailed: return "Could not allocate an image buffer."
        case .textureCreationFailed: return "Could not create a Metal texture."
        case .gpuFailed(let reason): return "GPU denoise failed: \(reason)"
        case .invalidImage: return "The image to denoise is empty or has an invalid size."
        case .imageTooLarge(let pixels): return "Image is too large to denoise (\(pixels / 1_000_000) MP)."
        case .invalidConfiguration(let reason): return "Invalid denoiser configuration: \(reason)"
        case .modelOutputMissing(let name): return "The CoreML model produced no image named \(name)."
        case .unexpectedModelOutput: return "The CoreML model returned an unexpected tile size."
        case .encodeFailed: return "Could not encode the denoised image."
        case .stackMissing(let name): return "Denoised stack \(name) is missing."
        }
    }
}

// MARK: - Shared helpers

/// Color spaces are computed (not stored) so they stay concurrency-safe.
enum DenoiseColorSpace {
    static var workingLinear: CGColorSpace { CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)! }
    static var storedLinear: CGColorSpace { CGColorSpace(name: CGColorSpace.linearDisplayP3)! }
    static var srgb: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB)! }
}

enum PixelBufferFactory {
    static func make(width: Int, height: Int, pixelFormat: OSType) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw AIDenoiseError.pixelBufferFailed }
        return buffer
    }

    static func makeRGBAh(width: Int, height: Int) throws -> CVPixelBuffer {
        try make(width: width, height: height, pixelFormat: kCVPixelFormatType_64RGBAHalf)
    }

    static func makeBGRA8(size: Int) throws -> CVPixelBuffer {
        try make(width: size, height: size, pixelFormat: kCVPixelFormatType_32BGRA)
    }
}

private func applyEV(_ image: CIImage, ev: Double) -> CIImage {
    image.applyingFilter("CIExposureAdjust", parameters: ["inputEV": ev])
}

// MARK: - Protocol

struct DenoiseParameters: Sendable {
    var iso: Int?
    /// Multiplier on the estimated noise level (1 = nominal).
    var strength: Double = 1.0
    var progress: (@Sendable (Double) -> Void)?
}

/// A denoiser receives a linear, extended-Display-P3 image whose extent origin is (0, 0)
/// and returns the fully denoised image with the same extent. The engine blends
/// with the original according to the user's Amount slider.
protocol AIDenoiserProtocol: Sendable {
    var identifier: String { get }
    var displayName: String { get }
    func denoise(_ image: CIImage, parameters: DenoiseParameters, context: CIContext) throws -> CIImage
}

// MARK: - Metal wavelet + bilateral fallback

final class MetalWaveletBilateralDenoiser: AIDenoiserProtocol, @unchecked Sendable {
    let identifier = "fallback.wavelet-bilateral"
    let displayName = "Wavelet + Bilateral (Metal)"

    static let maxPixels = 60_000_000

    private struct ShrinkParams {
        var lumaScale: Float
        var chromaScale: Float
        var floorValue: Float
        var isFirst: Int32
    }

    private struct ChromaParams {
        var rangeScale: Float
        var floorValue: Float
        var radius: Int32
        var sigmaSpatial: Float
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let atrousPipeline: MTLComputePipelineState
    private let shrinkPipeline: MTLComputePipelineState
    private let combinePipeline: MTLComputePipelineState
    private let chromaPipeline: MTLComputePipelineState
    private let textureCache: CVMetalTextureCache

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw AIDenoiseError.metalUnavailable
        }
        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)

        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else {
                throw AIDenoiseError.shaderMissing(name)
            }
            return try device.makeComputePipelineState(function: function)
        }

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else {
            throw AIDenoiseError.metalUnavailable
        }

        self.device = device
        self.queue = queue
        self.atrousPipeline = try pipeline("atrous")
        self.shrinkPipeline = try pipeline("shrinkAccumulate")
        self.combinePipeline = try pipeline("combine")
        self.chromaPipeline = try pipeline("chromaBilateral")
        self.textureCache = cache
    }

    func denoise(_ image: CIImage, parameters: DenoiseParameters, context: CIContext) throws -> CIImage {
        let extent = image.extent.integral
        guard extent.width.isFinite, extent.height.isFinite, extent.width >= 8, extent.height >= 8 else {
            throw AIDenoiseError.invalidImage
        }
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width * height <= Self.maxPixels else { throw AIDenoiseError.imageTooLarge(width * height) }

        let working = DenoiseColorSpace.workingLinear
        let inputBuffer = try PixelBufferFactory.makeRGBAh(width: width, height: height)
        let outputBuffer = try PixelBufferFactory.makeRGBAh(width: width, height: height)
        context.render(image, to: inputBuffer, bounds: extent, colorSpace: working)

        let (sourceTexture, sourceRef) = try makeTexture(from: inputBuffer)
        let (outputTexture, outputRef) = try makeTexture(from: outputBuffer)
        let texA = try makeScratch(width: width, height: height)
        let texB = try makeScratch(width: width, height: height)
        let acc1 = try makeScratch(width: width, height: height)
        let acc2 = try makeScratch(width: width, height: height)

        // Noise model: sigma(x) = g * sqrt(x + floor), g grows with sqrt(ISO).
        let iso = Double(max(parameters.iso ?? 800, 50))
        let g = 0.0095 * (iso / 100).squareRoot() * max(parameters.strength, 0)
        let levelScales = [0.89, 0.20, 0.086]   // detail sigma per à-trous level (B3 spline)
        let thresholdK = 2.5
        let noiseFloor: Float = 0.01

        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw AIDenoiseError.gpuFailed("could not create a command buffer")
        }

        var current: MTLTexture = sourceTexture
        var accumIn = acc1
        var accumOut = acc2
        let lowTargets = [texA, texB, texA]

        for level in 0..<3 {
            let next = lowTargets[level]

            var step = Int32(1 << level)
            encoder.setComputePipelineState(atrousPipeline)
            encoder.setTexture(current, index: 0)
            encoder.setTexture(next, index: 1)
            encoder.setBytes(&step, length: MemoryLayout<Int32>.stride, index: 0)
            dispatch(encoder, atrousPipeline, width: width, height: height)

            let luma = Float(thresholdK * g * levelScales[level])
            var shrink = ShrinkParams(lumaScale: luma, chromaScale: luma * 2.5,
                                      floorValue: noiseFloor, isFirst: level == 0 ? 1 : 0)
            encoder.setComputePipelineState(shrinkPipeline)
            encoder.setTexture(current, index: 0)
            encoder.setTexture(next, index: 1)
            encoder.setTexture(accumIn, index: 2)
            encoder.setTexture(accumOut, index: 3)
            encoder.setBytes(&shrink, length: MemoryLayout<ShrinkParams>.stride, index: 0)
            dispatch(encoder, shrinkPipeline, width: width, height: height)

            swap(&accumIn, &accumOut)
            current = next
        }

        // accumIn = latest accumulated detail, accumOut = free, current = coarsest residual.
        encoder.setComputePipelineState(combinePipeline)
        encoder.setTexture(accumIn, index: 0)
        encoder.setTexture(current, index: 1)
        encoder.setTexture(sourceTexture, index: 2)
        encoder.setTexture(accumOut, index: 3)
        dispatch(encoder, combinePipeline, width: width, height: height)

        var chroma = ChromaParams(rangeScale: Float(g * 3), floorValue: noiseFloor, radius: 5, sigmaSpatial: 2.5)
        let chromaOutput = texB
        encoder.setComputePipelineState(chromaPipeline)
        encoder.setTexture(accumOut, index: 0)
        encoder.setTexture(chromaOutput, index: 1)
        encoder.setBytes(&chroma, length: MemoryLayout<ChromaParams>.stride, index: 0)
        dispatch(encoder, chromaPipeline, width: width, height: height)
        encoder.endEncoding()

        guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw AIDenoiseError.gpuFailed("could not create a blit encoder")
        }
        blit.copy(from: chromaOutput, to: outputTexture)
        blit.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        withExtendedLifetime((sourceRef, outputRef)) {}

        guard commandBuffer.status == .completed else {
            throw AIDenoiseError.gpuFailed(commandBuffer.error?.localizedDescription ?? "unknown error")
        }
        parameters.progress?(1.0)

        return CIImage(cvPixelBuffer: outputBuffer, options: [.colorSpace: working])
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    // MARK: Metal helpers

    private func makeTexture(from buffer: CVPixelBuffer) throws -> (MTLTexture, CVMetalTexture) {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, buffer, nil, .rgba16Float,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else {
            throw AIDenoiseError.textureCreationFailed
        }
        return (texture, cvTexture)
    }

    private func makeScratch(width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                                  width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw AIDenoiseError.textureCreationFailed
        }
        return texture
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder,
                          _ pipeline: MTLComputePipelineState,
                          width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    // MARK: Shaders

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant float3 kLuma = float3(0.2126f, 0.7152f, 0.0722f);

    struct ShrinkParams {
        float lumaScale;
        float chromaScale;
        float floorValue;
        int   isFirst;
    };

    struct ChromaParams {
        float rangeScale;
        float floorValue;
        int   radius;
        float sigmaSpatial;
    };

    static float softShrink(float v, float t) {
        return sign(v) * max(fabs(v) - t, 0.0f);
    }

    // B3-spline à-trous low-pass with hole spacing `step`.
    kernel void atrous(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant int &step [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
        int w = int(src.get_width());
        int h = int(src.get_height());
        if (int(gid.x) >= w || int(gid.y) >= h) { return; }
        const float k[3] = {0.25f, 0.5f, 0.25f};
        float4 acc = float4(0.0f);
        for (int j = -1; j <= 1; j++) {
            for (int i = -1; i <= 1; i++) {
                int x = clamp(int(gid.x) + i * step, 0, w - 1);
                int y = clamp(int(gid.y) + j * step, 0, h - 1);
                acc += src.read(uint2(x, y)) * (k[i + 1] * k[j + 1]);
            }
        }
        dst.write(acc, gid);
    }

    // detail = prev - next, soft-thresholded (signal-dependent), added to the accumulator.
    kernel void shrinkAccumulate(texture2d<float, access::read> prev [[texture(0)]],
                                 texture2d<float, access::read> next [[texture(1)]],
                                 texture2d<float, access::read> accIn [[texture(2)]],
                                 texture2d<float, access::write> accOut [[texture(3)]],
                                 constant ShrinkParams &p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= prev.get_width() || gid.y >= prev.get_height()) { return; }
        float3 a = prev.read(gid).rgb;
        float3 b = next.read(gid).rgb;
        float3 d = a - b;
        float level = max(dot(b, kLuma), 0.0f);
        float noise = sqrt(level + p.floorValue);
        float y = dot(d, kLuma);
        float3 c = d - float3(y);
        float yShrunk = softShrink(y, p.lumaScale * noise);
        float cLen = length(c);
        float cT = p.chromaScale * noise;
        float cFactor = cLen > 1e-6f ? max(cLen - cT, 0.0f) / cLen : 0.0f;
        float3 shrunk = float3(yShrunk) + c * cFactor;
        float3 prior = p.isFirst != 0 ? float3(0.0f) : accIn.read(gid).rgb;
        accOut.write(float4(prior + shrunk, 1.0f), gid);
    }

    kernel void combine(texture2d<float, access::read> accum [[texture(0)]],
                        texture2d<float, access::read> residual [[texture(1)]],
                        texture2d<float, access::read> original [[texture(2)]],
                        texture2d<float, access::write> dst [[texture(3)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
        float3 v = accum.read(gid).rgb + residual.read(gid).rgb;
        dst.write(float4(max(v, float3(0.0f)), original.read(gid).a), gid);
    }

    // Luma-guided bilateral smoothing of chroma only; luma is kept from the wavelet pass.
    kernel void chromaBilateral(texture2d<float, access::read> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]],
                                constant ChromaParams &p [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
        int w = int(src.get_width());
        int h = int(src.get_height());
        if (int(gid.x) >= w || int(gid.y) >= h) { return; }
        float4 center = src.read(gid);
        float yc = dot(center.rgb, kLuma);
        float sigmaR = p.rangeScale * sqrt(max(yc, 0.0f) + p.floorValue);
        float inv2S = 1.0f / (2.0f * p.sigmaSpatial * p.sigmaSpatial);
        float inv2R = 1.0f / (2.0f * sigmaR * sigmaR + 1e-12f);
        float3 chromaSum = float3(0.0f);
        float weightSum = 0.0f;
        for (int j = -p.radius; j <= p.radius; j++) {
            for (int i = -p.radius; i <= p.radius; i++) {
                int x = clamp(int(gid.x) + i, 0, w - 1);
                int y = clamp(int(gid.y) + j, 0, h - 1);
                float3 s = src.read(uint2(x, y)).rgb;
                float ys = dot(s, kLuma);
                float dy = ys - yc;
                float wgt = exp(-float(i * i + j * j) * inv2S - dy * dy * inv2R);
                chromaSum += (s - float3(ys)) * wgt;
                weightSum += wgt;
            }
        }
        float3 chroma = chromaSum / max(weightSum, 1e-6f);
        dst.write(float4(max(float3(yc) + chroma, float3(0.0f)), center.a), gid);
    }
    """
}

// MARK: - CoreML hook (NAFNet / SwinIR .mlpackage)

/// Requirements for the model: one image input and one image output of
/// `tileSize` × `tileSize` (32BGRA, sRGB-encoded, 0–255). Tiles are processed
/// with `overlap` pixels of context on every side and stitched without seams.
struct CoreMLDenoiserConfiguration: Sendable {
    var modelURL: URL                   // .mlpackage / .mlmodel (compiled on load) or .mlmodelc
    var inputName: String = "input"
    var outputName: String = "output"
    var tileSize: Int = 256
    var overlap: Int = 24
    var modelIdentifier: String = "coreml.custom"
    var displayName: String = "AI Denoise (CoreML)"
}

final class CoreMLDenoiser: AIDenoiserProtocol, @unchecked Sendable {
    let identifier: String
    let displayName: String

    private let model: MLModel
    private let configuration: CoreMLDenoiserConfiguration

    private init(model: MLModel, configuration: CoreMLDenoiserConfiguration) {
        self.model = model
        self.configuration = configuration
        self.identifier = configuration.modelIdentifier
        self.displayName = configuration.displayName
    }

    static func load(_ configuration: CoreMLDenoiserConfiguration) async throws -> CoreMLDenoiser {
        var url = configuration.modelURL
        if url.pathExtension == "mlpackage" || url.pathExtension == "mlmodel" {
            url = try await MLModel.compileModel(at: url)
        }
        let modelConfiguration = MLModelConfiguration()
        modelConfiguration.computeUnits = .all
        let model = try MLModel(contentsOf: url, configuration: modelConfiguration)
        return CoreMLDenoiser(model: model, configuration: configuration)
    }

    func denoise(_ image: CIImage, parameters: DenoiseParameters, context: CIContext) throws -> CIImage {
        let extent = image.extent.integral
        guard extent.width.isFinite, extent.height.isFinite, extent.width >= 1, extent.height >= 1 else {
            throw AIDenoiseError.invalidImage
        }
        let width = Int(extent.width)
        let height = Int(extent.height)
        let tile = configuration.tileSize
        let overlap = configuration.overlap
        guard tile > overlap * 2, overlap >= 0 else {
            throw AIDenoiseError.invalidConfiguration("tileSize must exceed twice the overlap")
        }
        let innerStep = tile - overlap * 2

        let working = DenoiseColorSpace.workingLinear
        let srgb = DenoiseColorSpace.srgb

        // Headroom + sRGB encoding so the model's 8-bit I/O is perceptually spaced.
        let encoded = applyEV(image, ev: AIDenoiseEngine.encodedHeadroomEV)
            .applyingFilter("CILinearToSRGBToneCurve")
            .clampedToExtent()

        let canvas = try PixelBufferFactory.makeRGBAh(width: width, height: height)
        let destination = CIRenderDestination(pixelBuffer: canvas)
        destination.colorSpace = working

        let tilesX = (width + innerStep - 1) / innerStep
        let tilesY = (height + innerStep - 1) / innerStep
        var finished = 0

        for ty in stride(from: 0, to: height, by: innerStep) {
            for tx in stride(from: 0, to: width, by: innerStep) {
                try Task.checkCancellation()

                let innerWidth = min(innerStep, width - tx)
                let innerHeight = min(innerStep, height - ty)
                let window = CGRect(x: extent.minX + CGFloat(tx - overlap),
                                    y: extent.minY + CGFloat(ty - overlap),
                                    width: CGFloat(tile), height: CGFloat(tile))

                let tileImage = encoded
                    .cropped(to: window)
                    .transformed(by: CGAffineTransform(translationX: -window.minX, y: -window.minY))
                let inputBuffer = try PixelBufferFactory.makeBGRA8(size: tile)
                context.render(tileImage, to: inputBuffer,
                               bounds: CGRect(x: 0, y: 0, width: tile, height: tile), colorSpace: srgb)

                let provider = try MLDictionaryFeatureProvider(
                    dictionary: [configuration.inputName: MLFeatureValue(pixelBuffer: inputBuffer)])
                let output = try model.prediction(from: provider)
                guard let outputBuffer = output.featureValue(for: configuration.outputName)?.imageBufferValue else {
                    throw AIDenoiseError.modelOutputMissing(configuration.outputName)
                }

                let predicted = CIImage(cvPixelBuffer: outputBuffer, options: [.colorSpace: srgb])
                guard Int(predicted.extent.width) == tile, Int(predicted.extent.height) == tile else {
                    throw AIDenoiseError.unexpectedModelOutput
                }
                let inner = predicted.cropped(to: CGRect(x: overlap, y: overlap,
                                                         width: innerWidth, height: innerHeight))
                let task = try context.startTask(toRender: inner, from: inner.extent,
                                                 to: destination, at: CGPoint(x: tx, y: ty))
                _ = try task.waitUntilCompleted()

                finished += 1
                parameters.progress?(Double(finished) / Double(tilesX * tilesY))
            }
        }

        let stitched = CIImage(cvPixelBuffer: canvas, options: [.colorSpace: working])
        return applyEV(stitched, ev: -AIDenoiseEngine.encodedHeadroomEV)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }
}

// MARK: - Denoised stack session

/// Plays back a stored denoise stack. It is not a RAW source, so white balance and
/// exposure must be applied by the Develop pipeline relative to `asShotWhiteBalance`.
final class DenoisedStackSession: RAWDecodeSession, @unchecked Sendable {
    let decoderIdentifier = "DenoisedStack"
    let supportsRAWParameters = false
    let asShotWhiteBalance: AsShotWhiteBalance
    let fullPixelSize: CGSize
    let renderScale = 1.0

    private let image: CIImage
    private let access: SecurityScopedAccess

    init(image: CIImage, asShot: AsShotWhiteBalance, access: SecurityScopedAccess) {
        self.image = image
        self.asShotWhiteBalance = asShot
        self.fullPixelSize = image.extent.size
        self.access = access
    }

    func render(parameters: RAWDecodeParameters) throws -> CIImage {
        image
    }
}

// MARK: - Engine

actor AIDenoiseEngine {
    /// Stacks are stored 2 EV darker so highlights above 1.0 survive 16-bit integer
    /// encoding. `loadStack` restores the exposure.
    static let encodedHeadroomEV: Double = -2

    private var denoiser: any AIDenoiserProtocol
    private let context: CIContext

    /// Defaults to `MetalWaveletBilateralDenoiser`.
    init(denoiser: (any AIDenoiserProtocol)? = nil) throws {
        self.context = AIDenoiseEngine.makeContext()
        self.denoiser = try denoiser ?? MetalWaveletBilateralDenoiser()
    }

    nonisolated static func makeContext() -> CIContext {
        CIContext(options: [
            .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
            .workingColorSpace: DenoiseColorSpace.workingLinear,
            .cacheIntermediates: false
        ])
    }

    nonisolated static func stackFileName(for asset: PhotoAsset) -> String {
        "\(asset.fileName).denoised.tif"
    }

    var activeDenoiserIdentifier: String { denoiser.identifier }
    var activeDenoiserName: String { denoiser.displayName }

    func setDenoiser(_ newDenoiser: any AIDenoiserProtocol) {
        denoiser = newDenoiser
    }

    /// Loads a `.mlpackage` / `.mlmodelc` and makes it the active denoiser.
    func installCoreMLModel(_ configuration: CoreMLDenoiserConfiguration) async throws {
        denoiser = try await CoreMLDenoiser.load(configuration)
    }

    /// Renders a linear as-shot base, denoises it, blends by `amount` (0–100) and
    /// writes the 16-bit TIFF stack next to the original. Runs synchronously on the
    /// engine actor; call it from a task, not from the main actor's critical path.
    func denoise(asset: PhotoAsset,
                 in folder: CatalogFolder,
                 session: any RAWDecodeSession,
                 amount: Double,
                 progress: (@Sendable (Double) -> Void)? = nil) throws -> AIDenoiseRecord {
        let blendAmount = min(max(amount, 0), 100) / 100

        var parameters = RAWDecodeParameters()
        parameters.baseTone = .linear
        let rendered = try session.render(parameters: parameters)
        let normalized = rendered.transformed(
            by: CGAffineTransform(translationX: -rendered.extent.minX, y: -rendered.extent.minY))
        let base = try materialize(normalized)

        try Task.checkCancellation()
        let denoised = try denoiser.denoise(
            base,
            parameters: DenoiseParameters(iso: asset.metadata?.iso, strength: 1.0, progress: progress),
            context: context)

        let blended: CIImage
        if blendAmount >= 0.995 {
            blended = denoised
        } else {
            let dissolve = CIFilter.dissolveTransition()
            dissolve.inputImage = base
            dissolve.targetImage = denoised
            dissolve.time = Float(blendAmount)
            blended = dissolve.outputImage ?? denoised
        }

        let stored = applyEV(blended, ev: Self.encodedHeadroomEV)
        guard let tiff = context.tiffRepresentation(of: stored,
                                                    format: .RGBA16,
                                                    colorSpace: DenoiseColorSpace.storedLinear) else {
            throw AIDenoiseError.encodeFailed
        }

        let fileName = Self.stackFileName(for: asset)
        try folder.withAccess { (root: URL) throws -> Void in
            let url = asset.sidecarURL(inFolderRoot: root)
                .deletingLastPathComponent()
                .appending(path: fileName, directoryHint: .notDirectory)
            try tiff.write(to: url, options: .atomic)
        }

        return AIDenoiseRecord(amount: amount,
                               modelIdentifier: denoiser.identifier,
                               outputFileName: fileName,
                               createdAt: Date())
    }

    /// Opens a stored stack as a decode session (security scope stays open while it lives).
    nonisolated func loadStack(for asset: PhotoAsset,
                               record: AIDenoiseRecord,
                               in folder: CatalogFolder,
                               asShot: AsShotWhiteBalance) throws -> any RAWDecodeSession {
        guard let fileName = record.outputFileName else {
            throw AIDenoiseError.stackMissing("(no file recorded)")
        }
        let root = try folder.resolveURL().url
        let access = SecurityScopedAccess(url: root)
        let url = asset.sidecarURL(inFolderRoot: root)
            .deletingLastPathComponent()
            .appending(path: fileName, directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: url.path),
              let image = CIImage(contentsOf: url) else {
            throw AIDenoiseError.stackMissing(fileName)
        }
        let restored = applyEV(image, ev: -Self.encodedHeadroomEV)
        return DenoisedStackSession(image: restored, asShot: asShot, access: access)
    }

    /// Removes the stack file. The caller clears `EditState.detail.aiDenoise`.
    nonisolated func deleteStack(for asset: PhotoAsset,
                                 record: AIDenoiseRecord,
                                 in folder: CatalogFolder) throws {
        guard let fileName = record.outputFileName else { return }
        try folder.withAccess { (root: URL) throws -> Void in
            let url = asset.sidecarURL(inFolderRoot: root)
                .deletingLastPathComponent()
                .appending(path: fileName, directoryHint: .notDirectory)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Internals

    /// Evaluates the (lazy) RAW render once into a half-float buffer so the
    /// denoiser and the final blend do not re-run the RAW decode.
    private func materialize(_ image: CIImage) throws -> CIImage {
        let extent = image.extent.integral
        guard extent.width.isFinite, extent.height.isFinite, extent.width >= 1, extent.height >= 1 else {
            throw AIDenoiseError.invalidImage
        }
        let buffer = try PixelBufferFactory.makeRGBAh(width: Int(extent.width), height: Int(extent.height))
        let working = DenoiseColorSpace.workingLinear
        context.render(image, to: buffer, bounds: extent, colorSpace: working)
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: working])
    }
}
