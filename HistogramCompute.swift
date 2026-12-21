//
//  HistogramCompute.swift
//  LrPad — Phase 4
//
//  Live histogram for the Develop module, computed from a small render of the
//  processed image (≤ 512 px long edge) so it stays cheap during slider drags.
//    • RGB and luma counts via vImageHistogramCalculation_ARGB8888
//    • Output is gamma-encoded sRGB, matching what the user sees on screen
//    • Debounced: rapid edits coalesce into one calculation
//

import Foundation
import Accelerate
import CoreImage
import CoreVideo
import SwiftUI

// MARK: - Data

struct HistogramData: Sendable, Equatable {
    static let binCount = 256

    var red: [Float]
    var green: [Float]
    var blue: [Float]
    var luma: [Float]
    /// Fraction of pixels in the darkest / brightest bin (clipping indicators).
    var clippedShadows: Double
    var clippedHighlights: Double

    static let empty = HistogramData(
        red: [Float](repeating: 0, count: binCount),
        green: [Float](repeating: 0, count: binCount),
        blue: [Float](repeating: 0, count: binCount),
        luma: [Float](repeating: 0, count: binCount),
        clippedShadows: 0,
        clippedHighlights: 0
    )
}

// MARK: - Calculator

enum HistogramError: Error, LocalizedError {
    case emptyImage
    case bufferFailed
    case vImageFailed(Int)

    var errorDescription: String? {
        switch self {
        case .emptyImage: return "Nothing to measure yet."
        case .bufferFailed: return "Could not allocate a histogram buffer."
        case .vImageFailed(let code): return "vImage histogram failed (\(code))."
        }
    }
}

enum HistogramCalculator {

    static let sampleLongEdge = 512

    /// Computes a histogram from `image` (linear, extended Display P3).
    /// Must run on the thread that owns `context`.
    static func compute(image: CIImage, context: CIContext) throws -> HistogramData {
        let sample = try downsampled(image)
        let extent = sample.extent

        // Luma: weight the linear RGB first, then gamma-encode during render.
        let lumaImage = sample.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.2126, y: 0.2126, z: 0.2126, w: 0),
            "inputGVector": CIVector(x: 0.7152, y: 0.7152, z: 0.7152, w: 0),
            "inputBVector": CIVector(x: 0.0722, y: 0.0722, z: 0.0722, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ])

        let rgb = try channelCounts(of: sample, extent: extent, context: context)
        let lumaCounts = try channelCounts(of: lumaImage, extent: extent, context: context)

        // Memory order is BGRA: slot 0 = blue, 1 = green, 2 = red, 3 = alpha.
        let pixelCount = Double(Int(extent.width) * Int(extent.height))
        let blue = normalizedFloats(rgb[0], pixelCount: pixelCount)
        let green = normalizedFloats(rgb[1], pixelCount: pixelCount)
        let red = normalizedFloats(rgb[2], pixelCount: pixelCount)
        let luma = normalizedFloats(lumaCounts[2], pixelCount: pixelCount)

        // Peak normalisation ignores the end bins so clipping spikes do not flatten the graph.
        let peak = max(
            red[1..<255].max() ?? 0, green[1..<255].max() ?? 0,
            blue[1..<255].max() ?? 0, luma[1..<255].max() ?? 0, 0.0001)
        let scaleFactor = 1 / peak

        return HistogramData(
            red: red.map { min($0 * scaleFactor, 1) },
            green: green.map { min($0 * scaleFactor, 1) },
            blue: blue.map { min($0 * scaleFactor, 1) },
            luma: luma.map { min($0 * scaleFactor, 1) },
            clippedShadows: Double(luma[0]) / Double(pixelCount),
            clippedHighlights: Double(luma[255]) / Double(pixelCount)
        )
    }

    // MARK: Steps

    private static func downsampled(_ image: CIImage) throws -> CIImage {
        let normalized = DevelopFilterChain.normalized(image)
        let extent = normalized.extent
        guard extent.width.isFinite, extent.height.isFinite, extent.width >= 1, extent.height >= 1 else {
            throw HistogramError.emptyImage
        }
        let longEdge = Double(max(extent.width, extent.height))
        var result = normalized
        if longEdge > Double(sampleLongEdge) {
            let resize = CIFilter.lanczosScaleTransform()
            resize.inputImage = normalized
            resize.scale = Float(Double(sampleLongEdge) / longEdge)
            resize.aspectRatio = 1
            guard let scaled = resize.outputImage else { throw HistogramError.emptyImage }
            result = scaled
        }
        let rect = result.extent.integral
        guard rect.width >= 1, rect.height >= 1 else { throw HistogramError.emptyImage }
        return DevelopFilterChain.normalized(result.cropped(to: rect))
    }

    /// Returns four 256-bin count arrays in BGRA memory order.
    private static func channelCounts(of image: CIImage, extent: CGRect, context: CIContext) throws -> [[Float]] {
        let width = Int(extent.width)
        let height = Int(extent.height)
        let buffer = try PixelBufferFactory.make(width: width, height: height,
                                                 pixelFormat: kCVPixelFormatType_32BGRA)
        context.render(image, to: buffer, bounds: extent, colorSpace: DenoiseColorSpace.srgb)

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw HistogramError.bufferFailed }

        var source = vImage_Buffer(data: base,
                                   height: vImagePixelCount(height),
                                   width: vImagePixelCount(width),
                                   rowBytes: CVPixelBufferGetBytesPerRow(buffer))

        let bins = HistogramData.binCount
        let storage = (0..<4).map { _ -> UnsafeMutablePointer<vImagePixelCount> in
            let pointer = UnsafeMutablePointer<vImagePixelCount>.allocate(capacity: bins)
            pointer.initialize(repeating: 0, count: bins)
            return pointer
        }
        defer {
            storage.forEach { pointer in
                pointer.deinitialize(count: bins)
                pointer.deallocate()
            }
        }

        var pointers: [UnsafeMutablePointer<vImagePixelCount>?] = storage.map { Optional($0) }
        let status = pointers.withUnsafeMutableBufferPointer { buffer in
            vImageHistogramCalculation_ARGB8888(&source, buffer.baseAddress!, vImage_Flags(kvImageNoFlags))
        }
        guard status == kvImageNoError else { throw HistogramError.vImageFailed(Int(status)) }

        return storage.map { pointer in
            (0..<bins).map { Float(pointer[$0]) }
        }
    }

    private static func normalizedFloats(_ counts: [Float], pixelCount: Double) -> [Float] {
        guard pixelCount > 0 else { return counts }
        return counts.map { Float(Double($0) / pixelCount) }
    }
}

// MARK: - Observable monitor (debounced)

@Observable
@MainActor
final class HistogramMonitor {

    private(set) var data: HistogramData = .empty
    private(set) var lastError: String?
    private var pending: Task<Void, Never>?

    /// Subscribes to a renderer so every processed-image change refreshes the histogram.
    func attach(to renderer: DevelopRenderer) {
        renderer.onProcessedImageChanged = { @MainActor [weak self, weak renderer] in
            guard let renderer else { return }
            self?.schedule(image: renderer.processedImage, context: renderer.ciContext)
        }
    }

    func detach(from renderer: DevelopRenderer) {
        renderer.onProcessedImageChanged = nil
        cancel()
    }

    func schedule(image: CIImage?, context: CIContext, debounce: Duration = .milliseconds(90)) {
        pending?.cancel()
        guard let image else {
            data = .empty
            return
        }
        pending = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            do {
                self.data = try HistogramCalculator.compute(image: image, context: context)
                self.lastError = nil
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}

// MARK: - Live readout (ISO, focal length, aperture, shutter)

struct HistogramReadout: Equatable, Sendable {
    var iso: String
    var focalLength: String
    var aperture: String
    var shutter: String

    init(metadata: CaptureMetadata?) {
        iso = metadata?.isoString ?? "ISO —"
        focalLength = metadata?.focalLengthString ?? "— mm"
        aperture = metadata?.apertureString ?? "f/—"
        shutter = metadata?.shutterSpeedString ?? "— sec"
    }
}

// MARK: - SwiftUI view

struct HistogramView: View {
    let data: HistogramData
    let metadata: CaptureMetadata?

    private static let plotHeight: CGFloat = 112

    private static let red = Color(red: 0.90, green: 0.27, blue: 0.25)
    private static let green = Color(red: 0.31, green: 0.75, blue: 0.33)
    private static let blue = Color(red: 0.27, green: 0.52, blue: 0.92)
    private static let plotBackground = Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x14 / 255)
    private static let frameBorder = Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x14 / 255)

    var body: some View {
        let readout = HistogramReadout(metadata: metadata)
        VStack(spacing: 4) {
            Canvas { context, size in
                draw(in: &context, size: size)
            }
            .frame(height: Self.plotHeight)
            .background(Self.plotBackground)
            .overlay(Rectangle().stroke(Self.frameBorder, lineWidth: 1))
            .overlay(alignment: .topLeading) { clipIndicator(active: data.clippedShadows > 0.001, color: Self.blue) }
            .overlay(alignment: .topTrailing) { clipIndicator(active: data.clippedHighlights > 0.001, color: Self.red) }

            HStack(spacing: 6) {
                Text(readout.iso)
                Text("·").foregroundStyle(.secondary)
                Text(readout.focalLength)
                Text("·").foregroundStyle(.secondary)
                Text(readout.aperture)
                Text("·").foregroundStyle(.secondary)
                Text(readout.shutter)
            }
            .font(.system(size: 11, weight: .regular, design: .default))
            .foregroundStyle(Color(white: 0.78))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        // Light channels add together, as in LrC's translucent overlay.
        context.blendMode = .plusLighter
        context.fill(path(for: data.red, size: size), with: .color(Self.red.opacity(0.55)))
        context.fill(path(for: data.green, size: size), with: .color(Self.green.opacity(0.55)))
        context.fill(path(for: data.blue, size: size), with: .color(Self.blue.opacity(0.55)))

        context.blendMode = .normal
        context.stroke(path(for: data.luma, size: size, closed: false),
                       with: .color(Color(white: 0.75).opacity(0.6)), lineWidth: 1)

        // Thin guide lines at the quartiles, like LrC's grid.
        for fraction in [0.25, 0.5, 0.75] {
            var guide = Path()
            let x = size.width * fraction
            guide.move(to: CGPoint(x: x, y: 0))
            guide.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(guide, with: .color(Color.white.opacity(0.06)), lineWidth: 1)
        }
    }

    private func path(for bins: [Float], size: CGSize, closed: Bool = true) -> Path {
        var path = Path()
        let count = bins.count
        guard count > 1 else { return path }
        let baseline = size.height
        if closed { path.move(to: CGPoint(x: 0, y: baseline)) }
        for (index, value) in bins.enumerated() {
            let x = size.width * CGFloat(index) / CGFloat(count - 1)
            let y = baseline * (1 - CGFloat(min(max(value, 0), 1)))
            if !closed && index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        if closed {
            path.addLine(to: CGPoint(x: size.width, y: baseline))
            path.closeSubpath()
        }
        return path
    }

    private func clipIndicator(active: Bool, color: Color) -> some View {
        Triangle()
            .fill(color)
            .frame(width: 8, height: 8)
            .padding(3)
            .opacity(active ? 1 : 0)
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
