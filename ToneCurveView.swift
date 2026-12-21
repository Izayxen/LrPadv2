//
//  ToneCurveView.swift
//  LrPad — Phase 6
//
//  Tone curve editor for the Develop panels:
//    • Channel picker: RGB, Red, Green, Blue
//    • Square point curve, at most 300 pt: tap to add a point, drag to move it,
//      double-tap an interior point to remove it. Endpoints move vertically only.
//    • Parametric section: four regions (Highlights, Lights, Darks, Shadows) and
//      three split points that keep their order.
//  Writes go through `settings`. Its subscript sanitises points, so x stays
//  sorted with pinned endpoints and minimum spacing.
//

import SwiftUI

// MARK: - Split regions

private enum SplitRegion {
    case shadows, midtones, highlights

    var keyPath: WritableKeyPath<ParametricCurve, Double> {
        switch self {
        case .shadows: return \.splitShadows
        case .midtones: return \.splitMidtones
        case .highlights: return \.splitHighlights
        }
    }

    var defaultValue: Double {
        switch self {
        case .shadows: return 25
        case .midtones: return 50
        case .highlights: return 75
        }
    }
}

// MARK: - Curve geometry

/// Maps between curve coordinates (0...1, y up) and view points (y down).
private struct CurveGeometry {
    let size: CGSize

    func screen(_ point: CurvePoint) -> CGPoint {
        CGPoint(x: CGFloat(point.x) * size.width,
                y: (1 - CGFloat(point.y)) * size.height)
    }

    func curve(at location: CGPoint) -> CurvePoint {
        let x = size.width > 0 ? location.x / size.width : 0
        let y = size.height > 0 ? 1 - location.y / size.height : 0
        return CurvePoint(x: Double(min(max(x, 0), 1)),
                          y: Double(min(max(y, 0), 1)))
    }
}

// MARK: - View

struct ToneCurveView: View {
    @Binding var settings: ToneCurveSettings

    @State private var channel: CurveChannel = .rgb
    @State private var activeIndex: Int?
    @State private var dragBegan = false

    private static let hitRadius: CGFloat = 16
    private static let minSpacing = ToneCurveSettings.minPointSpacing
    private static let maxGraphSide: CGFloat = 300
    private static let splitGap = 5.0

    private var points: [CurvePoint] { settings[channel] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Channel", selection: $channel) {
                Text("RGB").tag(CurveChannel.rgb)
                Text("Red").tag(CurveChannel.red)
                Text("Green").tag(CurveChannel.green)
                Text("Blue").tag(CurveChannel.blue)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            curveGraph
                .frame(maxWidth: Self.maxGraphSide)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)

            HStack(alignment: .firstTextBaseline) {
                Text("Tap to add · drag to move · double-tap to remove")
                    .font(LrCTheme.font(10))
                    .foregroundStyle(LrCTheme.textSecondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("Reset Curve") {
                    updateCurve { $0[channel] = ToneCurveSettings.linear }
                }
                .buttonStyle(.plain)
                .font(LrCTheme.font(10))
                .foregroundStyle(LrCTheme.textSecondary)
            }

            parametricControls
        }
    }

    // MARK: Graph

    private var curveGraph: some View {
        GeometryReader { proxy in
            let geometry = CurveGeometry(size: proxy.size)
            Canvas { context, size in
                drawGraph(&context, size: size)
            }
            .contentShape(Rectangle())
            .gesture(editGesture(geometry))
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { tap in
                    removePoint(near: tap.location, geometry: geometry)
                }
            )
        }
        .background(LrCTheme.fieldBackground)
        .overlay(Rectangle().stroke(LrCTheme.border, lineWidth: 1))
    }

    private func drawGraph(_ context: inout GraphicsContext, size: CGSize) {
        let geometry = CurveGeometry(size: size)

        var grid = Path()
        for quarter in 1...3 {
            let f = CGFloat(quarter) / 4
            grid.move(to: CGPoint(x: size.width * f, y: 0))
            grid.addLine(to: CGPoint(x: size.width * f, y: size.height))
            grid.move(to: CGPoint(x: 0, y: size.height * f))
            grid.addLine(to: CGPoint(x: size.width, y: size.height * f))
        }
        context.stroke(grid, with: .color(.white.opacity(0.07)), lineWidth: 1)

        var baseline = Path()
        baseline.move(to: CGPoint(x: 0, y: size.height))
        baseline.addLine(to: CGPoint(x: size.width, y: 0))
        context.stroke(baseline,
                       with: .color(.white.opacity(0.25)),
                       style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

        let pts = points
        var curve = Path()
        for (index, sample) in Self.sampledCurve(pts, count: 128).enumerated() {
            let p = geometry.screen(sample)
            if index == 0 {
                curve.move(to: p)
            } else {
                curve.addLine(to: p)
            }
        }
        context.stroke(curve, with: .color(Self.color(for: channel)), lineWidth: 1.5)

        for (index, point) in pts.enumerated() {
            let p = geometry.screen(point)
            let radius: CGFloat = index == activeIndex ? 6 : 4
            let dot = Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius,
                                             width: radius * 2, height: radius * 2))
            context.fill(dot, with: .color(index == activeIndex ? LrCTheme.accent : LrCTheme.textPrimary))
            context.stroke(dot, with: .color(LrCTheme.border), lineWidth: 1)
        }
    }

    /// Monotone cubic (Fritsch–Carlson) through the control points. This is the same
    /// interpolation `ColorLUTBuilder` bakes into the LUT, so the drawn curve matches
    /// the rendered one.
    static func sampledCurve(_ input: [CurvePoint], count: Int) -> [CurvePoint] {
        let pts = ToneCurveSettings.sanitized(input)
        let n = pts.count
        guard n >= 2, count >= 2 else { return pts }

        var h: [Double] = []
        var delta: [Double] = []
        for i in 0..<(n - 1) {
            let dx = pts[i + 1].x - pts[i].x
            h.append(dx)
            delta.append((pts[i + 1].y - pts[i].y) / dx)
        }

        var m = [Double](repeating: 0, count: n)
        if n == 2 {
            m[0] = delta[0]
            m[1] = delta[0]
        } else {
            for i in 1..<(n - 1) {
                if delta[i - 1] * delta[i] <= 0 {
                    m[i] = 0
                } else {
                    let w1 = 2 * h[i] + h[i - 1]
                    let w2 = h[i] + 2 * h[i - 1]
                    m[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i])
                }
            }
            m[0] = Self.endSlope(h[0], h[1], delta[0], delta[1])
            m[n - 1] = Self.endSlope(h[n - 2], h[n - 3], delta[n - 2], delta[n - 3])
        }

        var result: [CurvePoint] = []
        result.reserveCapacity(count)
        var segment = 0
        for k in 0..<count {
            let x = Double(k) / Double(count - 1)
            while segment < n - 2 && x > pts[segment + 1].x { segment += 1 }
            let t = min(max((x - pts[segment].x) / h[segment], 0), 1)
            let t2 = t * t
            let t3 = t2 * t
            let y = (2 * t3 - 3 * t2 + 1) * pts[segment].y
                + (t3 - 2 * t2 + t) * h[segment] * m[segment]
                + (-2 * t3 + 3 * t2) * pts[segment + 1].y
                + (t3 - t2) * h[segment] * m[segment + 1]
            result.append(CurvePoint(x: x, y: min(max(y, 0), 1)))
        }
        return result
    }

    private static func endSlope(_ h0: Double, _ h1: Double, _ d0: Double, _ d1: Double) -> Double {
        var slope = ((2 * h0 + h1) * d0 - h0 * d1) / (h0 + h1)
        if slope * d0 <= 0 {
            slope = 0
        } else if d0 * d1 <= 0 && abs(slope) > 3 * abs(d0) {
            slope = 3 * d0
        }
        return slope
    }

    private static func color(for channel: CurveChannel) -> Color {
        switch channel {
        case .rgb: return LrCTheme.textPrimary
        case .red: return Color(hex: 0xE5483F)
        case .green: return Color(hex: 0x4CAF50)
        case .blue: return Color(hex: 0x3D7BE5)
        }
    }

    // MARK: Editing gestures

    private func editGesture(_ geometry: CurveGeometry) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { gesture in
                if !dragBegan {
                    dragBegan = true
                    beginDrag(at: gesture.startLocation, geometry: geometry)
                }
                moveActivePoint(to: gesture.location, geometry: geometry)
            }
            .onEnded { _ in
                dragBegan = false
                activeIndex = nil
            }
    }

    /// Grabs the nearest point, or inserts a new one where the touch began.
    private func beginDrag(at start: CGPoint, geometry: CurveGeometry) {
        activeIndex = nil
        var pts = points

        if let index = nearestIndex(to: start, in: pts, geometry: geometry) {
            activeIndex = index
            return
        }

        let candidate = geometry.curve(at: start)
        guard let next = pts.firstIndex(where: { $0.x > candidate.x }), next > 0 else { return }
        let previous = next - 1
        guard candidate.x - pts[previous].x >= Self.minSpacing,
              pts[next].x - candidate.x >= Self.minSpacing else { return }

        pts.insert(candidate, at: next)
        commit(pts)
        activeIndex = next
    }

    /// Moves the grabbed point. Endpoints keep their x; interior points stay between neighbours.
    private func moveActivePoint(to location: CGPoint, geometry: CurveGeometry) {
        guard let index = activeIndex else { return }
        var pts = points
        guard index < pts.count else { return }

        var target = geometry.curve(at: location)
        if index == 0 {
            target.x = 0
        } else if index == pts.count - 1 {
            target.x = 1
        } else {
            target.x = min(max(target.x, pts[index - 1].x + Self.minSpacing),
                           pts[index + 1].x - Self.minSpacing)
        }
        pts[index] = target
        commit(pts)
    }

    /// Removes the interior point under a double-tap. Endpoints are never removed.
    private func removePoint(near location: CGPoint, geometry: CurveGeometry) {
        var pts = points
        guard let index = nearestIndex(to: location, in: pts, geometry: geometry),
              index > 0, index < pts.count - 1 else { return }
        pts.remove(at: index)
        commit(pts)
        activeIndex = nil
    }

    private func nearestIndex(to location: CGPoint, in pts: [CurvePoint], geometry: CurveGeometry) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for (index, point) in pts.enumerated() {
            let p = geometry.screen(point)
            let distance = hypot(p.x - location.x, p.y - location.y)
            if distance <= Self.hitRadius, distance < (best?.distance ?? .greatestFiniteMagnitude) {
                best = (index, distance)
            }
        }
        return best?.index
    }

    // MARK: Writes

    private func commit(_ pts: [CurvePoint]) {
        updateCurve { $0[channel] = pts }
    }

    /// Applies a change to a copy and writes it back as one value.
    private func updateCurve(_ change: (inout ToneCurveSettings) -> Void) {
        var copy = settings
        change(&copy)
        settings = copy
    }

    // MARK: Parametric

    private var parametricControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Parametric")
                    .font(LrCTheme.font(11, weight: .semibold))
                Spacer(minLength: 0)
                Button("Reset") {
                    updateCurve { $0.parametric = ParametricCurve() }
                }
                .buttonStyle(.plain)
                .font(LrCTheme.font(10))
                .foregroundStyle(LrCTheme.textSecondary)
            }

            toneRegionSlider("Highlights", \.highlights)
            toneRegionSlider("Lights", \.lights)
            toneRegionSlider("Darks", \.darks)
            toneRegionSlider("Shadows", \.shadows)

            Text("Regions")
                .font(LrCTheme.font(10, weight: .semibold))
                .foregroundStyle(LrCTheme.textSecondary)
                .padding(.top, 4)

            splitSlider("Shadow split", .shadows)
            splitSlider("Midtone split", .midtones)
            splitSlider("Highlight split", .highlights)
        }
    }

    private func toneRegionSlider(_ title: String,
                                  _ keyPath: WritableKeyPath<ParametricCurve, Double>) -> some View {
        LrCSlider(
            title: title,
            value: parametricBinding(keyPath),
            range: -100...100,
            isBipolar: true,
            display: LrCFormat.signed,
            onReset: { updateCurve { $0.parametric[keyPath: keyPath] = 0 } }
        )
    }

    private func splitSlider(_ title: String, _ region: SplitRegion) -> some View {
        LrCSlider(
            title: title,
            value: splitBinding(region),
            range: 0...100,
            display: LrCFormat.plain,
            onReset: { updateCurve { $0.parametric[keyPath: region.keyPath] = region.defaultValue } }
        )
    }

    private func parametricBinding(_ keyPath: WritableKeyPath<ParametricCurve, Double>) -> Binding<Double> {
        Binding(
            get: { settings.parametric[keyPath: keyPath] },
            set: { value in updateCurve { $0.parametric[keyPath: keyPath] = value } }
        )
    }

    /// Split points keep their order with a minimum gap between neighbours.
    private func splitBinding(_ region: SplitRegion) -> Binding<Double> {
        Binding(
            get: { settings.parametric[keyPath: region.keyPath] },
            set: { proposed in
                let (lower, upper) = splitBounds(region, in: settings.parametric)
                let clamped = min(max(proposed, lower), upper)
                updateCurve { $0.parametric[keyPath: region.keyPath] = clamped }
            }
        )
    }

    /// Returns the allowed range for a split. Uses min/max instead of ClosedRange,
    /// which traps when the bounds cross.
    private func splitBounds(_ region: SplitRegion, in parametric: ParametricCurve) -> (Double, Double) {
        let gap = Self.splitGap
        switch region {
        case .shadows:
            return (5, parametric.splitMidtones - gap)
        case .midtones:
            return (parametric.splitShadows + gap, parametric.splitHighlights - gap)
        case .highlights:
            return (parametric.splitMidtones + gap, 95)
        }
    }
}
