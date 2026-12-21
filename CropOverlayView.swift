//
//  CropOverlayView.swift
//  LrPad — Phase 5
//
//  Crop & Straighten for the R tool. The overlay edits CropSettings.rect in the
//  full, straightened canvas (quarter turns and straighten applied, crop not), so
//  the handles sit on the picture exactly as the user sees it.
//    • Dimming outside the crop, rule-of-thirds grid, 8 handles
//    • Corner / edge / move drags with optional aspect lock (CropSettings.aspectRatio)
//    • Straighten ruler (±45°), double-tap to reset
//

import SwiftUI

// MARK: - Handles & math

enum CropHandle: Equatable, Sendable {
    case move
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var movesLeft: Bool { self == .topLeft || self == .left || self == .bottomLeft }
    var movesRight: Bool { self == .topRight || self == .right || self == .bottomRight }
    var movesTop: Bool { self == .topLeft || self == .top || self == .topRight }
    var movesBottom: Bool { self == .bottomLeft || self == .bottom || self == .bottomRight }
}

enum CropMath {

    static let minSize: CGFloat = 32
    static let handleHitRadius: CGFloat = 22

    /// Resizes or moves `start` by `delta` (canvas pixels, top-left origin).
    /// With a `ratio` (width / height, pixels) the rect keeps that shape and stays inside the canvas.
    static func resize(_ start: NormalizedRect,
                       handle: CropHandle,
                       delta: CGSize,
                       canvas: CGSize,
                       ratio: Double?) -> NormalizedRect {
        let width = canvas.width
        let height = canvas.height
        guard width > 0, height > 0 else { return start }

        let r = CGRect(x: CGFloat(start.x) * width,
                       y: CGFloat(start.y) * height,
                       width: CGFloat(start.width) * width,
                       height: CGFloat(start.height) * height)

        if handle == .move {
            let x = min(max(r.minX + delta.width, 0), width - r.width)
            let y = min(max(r.minY + delta.height, 0), height - r.height)
            return normalized(CGRect(x: x, y: y, width: r.width, height: r.height), canvas: canvas)
        }

        let horizontal = handle.movesLeft || handle.movesRight
        let vertical = handle.movesTop || handle.movesBottom
        let pointerX = (handle.movesLeft ? r.minX : r.maxX) + delta.width
        let pointerY = (handle.movesTop ? r.minY : r.maxY) + delta.height

        guard let ratio, ratio > 0 else {
            var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
            if handle.movesLeft { minX = min(max(pointerX, 0), maxX - minSize) }
            if handle.movesRight { maxX = max(min(pointerX, width), minX + minSize) }
            if handle.movesTop { minY = min(max(pointerY, 0), maxY - minSize) }
            if handle.movesBottom { maxY = max(min(pointerY, height), minY + minSize) }
            return normalized(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY), canvas: canvas)
        }

        let k = CGFloat(ratio)
        let anchorX = handle.movesLeft ? r.maxX : r.minX
        let anchorY = handle.movesTop ? r.maxY : r.minY
        let signX: CGFloat = handle.movesLeft ? -1 : 1
        let signY: CGFloat = handle.movesTop ? -1 : 1
        let maxWidth = signX < 0 ? anchorX : width - anchorX
        let maxHeight = signY < 0 ? anchorY : height - anchorY

        var w: CGFloat
        var h: CGFloat
        if horizontal && vertical {
            w = min(max(abs(pointerX - anchorX), abs(pointerY - anchorY) * k), maxWidth, maxHeight * k)
            w = max(w, minSize)
            h = w / k
        } else if horizontal {
            w = max(min(abs(pointerX - anchorX), maxWidth, height * k), minSize)
            h = w / k
        } else {
            h = max(min(abs(pointerY - anchorY), maxHeight, width / k), minSize)
            w = h * k
        }

        let x: CGFloat = horizontal
            ? (signX < 0 ? anchorX - w : anchorX)
            : min(max(r.midX - w / 2, 0), width - w)
        let y: CGFloat = vertical
            ? (signY < 0 ? anchorY - h : anchorY)
            : min(max(r.midY - h / 2, 0), height - h)

        return normalized(CGRect(x: x, y: y, width: w, height: h), canvas: canvas)
    }

    /// Which handle (if any) a touch at `point` grabs. Corners win over edges, edges over move.
    static func handle(at point: CGPoint, in box: CGRect) -> CropHandle? {
        let t = handleHitRadius
        let nearLeft = abs(point.x - box.minX) < t
        let nearRight = abs(point.x - box.maxX) < t
        let nearTop = abs(point.y - box.minY) < t
        let nearBottom = abs(point.y - box.maxY) < t
        let inX = point.x >= box.minX - t && point.x <= box.maxX + t
        let inY = point.y >= box.minY - t && point.y <= box.maxY + t

        if nearLeft && nearTop { return .topLeft }
        if nearRight && nearTop { return .topRight }
        if nearLeft && nearBottom { return .bottomLeft }
        if nearRight && nearBottom { return .bottomRight }
        if nearLeft && inY { return .left }
        if nearRight && inY { return .right }
        if nearTop && inX { return .top }
        if nearBottom && inX { return .bottom }
        if box.contains(point) { return .move }
        return nil
    }

    static func normalized(_ rect: CGRect, canvas: CGSize) -> NormalizedRect {
        NormalizedRect(x: Double(rect.minX / canvas.width),
                       y: Double(rect.minY / canvas.height),
                       width: Double(rect.width / canvas.width),
                       height: Double(rect.height / canvas.height))
    }
}

// MARK: - Overlay

struct CropOverlayView: View {
    @Binding var crop: CropSettings
    /// Full, straightened canvas size in pixels (`DevelopRenderer.imageSize` in crop mode).
    let canvasSize: CGSize
    /// Where that canvas is displayed, in points, top-left origin.
    let frame: CGRect

    @State private var drag: CropDrag?

    private struct CropDrag {
        let start: NormalizedRect
        let handle: CropHandle
    }

    /// Computes the on-screen frame of the canvas from the renderer's zoom and pan.
    /// `pan` is in drawable pixels with +y down, as in `LoupeViewState`.
    static func imageFrame(viewSize: CGSize,
                           canvasSize: CGSize,
                           pointsPerCanvasPixel: CGFloat,
                           pan: CGPoint,
                           displayScale: CGFloat) -> CGRect {
        let w = canvasSize.width * pointsPerCanvasPixel
        let h = canvasSize.height * pointsPerCanvasPixel
        return CGRect(x: (viewSize.width - w) / 2 + pan.x / displayScale,
                      y: (viewSize.height - h) / 2 + pan.y / displayScale,
                      width: w,
                      height: h)
    }

    private var box: CGRect {
        CGRect(x: frame.minX + CGFloat(crop.rect.x) * frame.width,
               y: frame.minY + CGFloat(crop.rect.y) * frame.height,
               width: CGFloat(crop.rect.width) * frame.width,
               height: CGFloat(crop.rect.height) * frame.height)
    }

    var body: some View {
        Canvas { context, _ in
            let box = self.box

            var shade = Path(frame)
            shade.addRect(box)
            context.fill(shade, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))

            context.stroke(Path(box), with: .color(.white.opacity(0.9)), lineWidth: 1)

            var grid = Path()
            for index in 1...2 {
                let f = CGFloat(index) / 3
                let x = box.minX + box.width * f
                let y = box.minY + box.height * f
                grid.move(to: CGPoint(x: x, y: box.minY))
                grid.addLine(to: CGPoint(x: x, y: box.maxY))
                grid.move(to: CGPoint(x: box.minX, y: y))
                grid.addLine(to: CGPoint(x: box.maxX, y: y))
            }
            context.stroke(grid, with: .color(.white.opacity(0.35)), lineWidth: 0.5)

            for point in Self.handlePoints(for: box) {
                let rect = CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
                context.fill(Path(rect), with: .color(.white))
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { handleDrag($0) }
                .onEnded { _ in drag = nil }
        )
    }

    private static func handlePoints(for box: CGRect) -> [CGPoint] {
        [
            CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.midX, y: box.minY),
            CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.midY),
            CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.midX, y: box.maxY),
            CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.minX, y: box.midY)
        ]
    }

    private func handleDrag(_ value: DragGesture.Value) {
        guard canvasSize.width > 0, canvasSize.height > 0, frame.width > 0, frame.height > 0 else { return }

        if drag == nil {
            guard let handle = CropMath.handle(at: value.startLocation, in: box) else { return }
            drag = CropDrag(start: crop.rect, handle: handle)
        }
        guard let drag else { return }

        // Points -> canvas pixels, so ratio locks are exact in the image's own units.
        let delta = CGSize(width: value.translation.width * canvasSize.width / frame.width,
                           height: value.translation.height * canvasSize.height / frame.height)
        let imageAspect = Double(canvasSize.width / canvasSize.height)
        let ratio = crop.aspectRatio(imageAspect: imageAspect)
        crop.rect = CropMath.resize(drag.start,
                                    handle: drag.handle,
                                    delta: delta,
                                    canvas: canvasSize,
                                    ratio: ratio)
    }
}

// MARK: - Straighten wheel

struct CropAngleWheel: View {
    @Binding var crop: CropSettings
    @State private var dragStartAngle: Double?

    private let pointsPerDegree: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Straighten")
                    .font(LrCTheme.font(11, weight: .semibold))
                Spacer()
                Text(String(format: "%+.1f°", crop.angle))
                    .font(LrCTheme.numeric(11))
                    .foregroundStyle(crop.angle == 0 ? LrCTheme.textSecondary : LrCTheme.textPrimary)
            }

            Canvas { context, size in
                let midX = size.width / 2
                let shift = CGFloat(crop.angle) * pointsPerDegree
                for degree in -60...60 {
                    let x = midX + CGFloat(degree) * pointsPerDegree - shift
                    guard x >= 0, x <= size.width else { continue }
                    let isMajor = degree % 5 == 0
                    let tickHeight = size.height * (isMajor ? 0.6 : 0.32)
                    var tick = Path()
                    tick.move(to: CGPoint(x: x, y: size.height))
                    tick.addLine(to: CGPoint(x: x, y: size.height - tickHeight))
                    context.stroke(tick,
                                   with: .color(LrCTheme.textSecondary.opacity(isMajor ? 0.9 : 0.5)),
                                   lineWidth: 1)
                }
                var centre = Path()
                centre.move(to: CGPoint(x: midX, y: 0))
                centre.addLine(to: CGPoint(x: midX, y: size.height))
                context.stroke(centre, with: .color(LrCTheme.accent), lineWidth: 1)
            }
            .frame(height: 30)
            .background(LrCTheme.fieldBackground)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if dragStartAngle == nil { dragStartAngle = crop.angle }
                        let start = dragStartAngle ?? 0
                        crop.setAngle(start + Double(value.translation.width / pointsPerDegree))
                    }
                    .onEnded { _ in dragStartAngle = nil }
            )
            .onTapGesture(count: 2) {
                crop.setAngle(0)
            }
        }
    }
}

// MARK: - Crop controls (right panel, crop tool active)

struct CropControlsView: View {
    @Binding var crop: CropSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Crop")
                .font(LrCTheme.font(11, weight: .semibold))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 4)], alignment: .leading, spacing: 4) {
                ForEach(CropAspect.allCases) { aspect in
                    LrCChip(title: aspect.title, isOn: crop.aspect == aspect) {
                        crop.aspect = aspect
                    }
                }
            }

            HStack(spacing: 4) {
                LrCChip(title: "Portrait", systemImage: "rectangle.portrait", isOn: crop.swapsOrientation) {
                    crop.swapsOrientation.toggle()
                }
                LrCChip(title: "Rotate 90°", systemImage: "rotate.right", isOn: false) {
                    crop.quarterTurns = (crop.quarterTurns + 1) % 4
                }
                Spacer(minLength: 0)
            }

            CropAngleWheel(crop: $crop)

            HStack {
                Spacer()
                Button("Reset Crop") {
                    crop = CropSettings()
                }
                .buttonStyle(.plain)
                .font(LrCTheme.font(11))
                .foregroundStyle(LrCTheme.textSecondary)
            }
        }
    }
}
