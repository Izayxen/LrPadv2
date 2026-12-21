//
//  ColorLUTBuilder.swift
//  LrPad — Phase 4
//
//  Bakes every per-pixel colour/tone adjustment into one 3D LUT that Core Image
//  applies with CIColorCubeWithColorSpace (Display P3, gamma-encoded, so the maths
//  behaves perceptually):
//    Contrast / Highlights / Shadows / Whites / Blacks / Dehaze (luma-driven)
//    -> Vibrance / Saturation -> Tone curve (parametric + point RGB) -> HSL -> B&W
//  Spatial effects (clarity, texture, sharpening, noise reduction, vignette,
//  masks) live in MetalRenderPipeline.swift.
//

import Foundation
import CoreGraphics
import simd

// MARK: - Settings (hashable cache key)

struct ColorLUTSettings: Hashable, Sendable {
    var contrast: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var whites: Double = 0
    var blacks: Double = 0
    var dehaze: Double = 0
    var vibrance: Double = 0
    var saturation: Double = 0
    var isBlackAndWhite = false
    var toneCurve = ToneCurveSettings()
    var hsl = HSLAdjustments()

    var isIdentity: Bool { self == ColorLUTSettings() }
}

extension ColorLUTSettings {
    init(edit: EditState) {
        self.init()
        contrast = edit.basic.contrast
        highlights = edit.basic.highlights
        shadows = edit.basic.shadows
        whites = edit.basic.whites
        blacks = edit.basic.blacks
        dehaze = edit.basic.dehaze
        vibrance = edit.basic.vibrance
        saturation = edit.basic.saturation
        isBlackAndWhite = edit.basic.treatment == .blackAndWhite
        toneCurve = edit.toneCurve
        hsl = edit.hsl
    }

    /// Local (mask) adjustments reuse the same LUT maths.
    init(local: LocalAdjustments) {
        self.init()
        contrast = local.contrast
        highlights = local.highlights
        shadows = local.shadows
        saturation = local.saturation
        dehaze = local.dehaze
    }
}

// MARK: - Builder

enum ColorLUTBuilder {

    static var lutColorSpace: CGColorSpace { CGColorSpace(name: CGColorSpace.displayP3)! }

    private static let tableSize = 1025
    private static let luma = SIMD3<Float>(0.2126, 0.7152, 0.0722)
    private static let bandCenters: [Float] = [0, 30, 60, 120, 180, 240, 270, 300]

    private struct SharedBuffer: @unchecked Sendable {
        let base: UnsafeMutablePointer<Float>
    }

    private struct Context: Sendable {
        var toneMap: [Float]
        var curveR: [Float]
        var curveG: [Float]
        var curveB: [Float]
        var hueShift: [Float]
        var satAdjust: [Float]
        var lumAdjust: [Float]
        var saturation: Float
        var vibrance: Float
        var hasTone: Bool
        var hasSatVib: Bool
        var hasCurves: Bool
        var hasHSL: Bool
        var isBW: Bool
    }

    /// Returns float32 RGBA cube data (red varies fastest) for CIColorCube.
    static func build(_ settings: ColorLUTSettings, dimension n: Int = 33) -> Data {
        let context = makeContext(settings)
        var floats = [Float](repeating: 0, count: n * n * n * 4)
        let scale = 1 / Float(n - 1)

        floats.withUnsafeMutableBufferPointer { buffer in
            let shared = SharedBuffer(base: buffer.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: n) { b in
                for g in 0..<n {
                    for r in 0..<n {
                        let out = transform(SIMD3<Float>(Float(r), Float(g), Float(b)) * scale, context)
                        let index = ((b * n + g) * n + r) * 4
                        shared.base[index] = out.x
                        shared.base[index + 1] = out.y
                        shared.base[index + 2] = out.z
                        shared.base[index + 3] = 1
                    }
                }
            }
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: Per-sample transform

    private static func transform(_ input: SIMD3<Float>, _ k: Context) -> SIMD3<Float> {
        var c = input

        if k.hasTone {
            let y = simd_dot(c, luma)
            let target = lookup(k.toneMap, y)
            let gain = min(target / max(y, 1e-4), 8)
            let blend = smooth(0, 0.12, y)
            c = (c + SIMD3<Float>(repeating: target - y)) * (1 - blend) + c * gain * blend
            c = simd_max(c, SIMD3<Float>(repeating: 0))
        }

        if k.hasSatVib {
            let y = simd_dot(c, luma)
            let mx = max(c.x, max(c.y, c.z))
            let mn = min(c.x, min(c.y, c.z))
            let sat0 = mx > 1e-5 ? (mx - mn) / mx : 0
            var factor = 1 + k.saturation
            if k.vibrance > 0 {
                let skin = max(0, 1 - abs(rgbToHSV(c).h - 30) / 25)
                factor *= 1 + k.vibrance * (1 - sat0) * (1 - 0.5 * skin)
            } else if k.vibrance < 0 {
                factor *= 1 + k.vibrance * (0.5 + 0.5 * sat0)
            }
            factor = max(factor, 0)
            c = SIMD3<Float>(repeating: y) + (c - SIMD3<Float>(repeating: y)) * factor
        }

        if k.hasCurves {
            c = SIMD3<Float>(lookup(k.curveR, c.x), lookup(k.curveG, c.y), lookup(k.curveB, c.z))
        }

        if k.hasHSL {
            var (h, s, v) = rgbToHSV(c)
            let (i, j, t) = bandWeights(h)
            let hueShift = k.hueShift[i] + (k.hueShift[j] - k.hueShift[i]) * t
            let satAdj = k.satAdjust[i] + (k.satAdjust[j] - k.satAdjust[i]) * t
            let lumAdj = k.lumAdjust[i] + (k.lumAdjust[j] - k.lumAdjust[i]) * t
            let weight = smooth(0.02, 0.20, s) * smooth(0, 0.05, v)
            if !k.isBW {
                h += hueShift * weight
                s = min(max(s * (1 + satAdj * weight), 0), 1)
            }
            v = max(v * (1 + 0.6 * lumAdj * weight), 0)
            c = hsvToRGB(h, s, v)
        }

        if k.isBW {
            let y = simd_dot(c, luma)
            c = SIMD3<Float>(repeating: y)
        }
        return c
    }

    // MARK: Context

    private static func makeContext(_ s: ColorLUTSettings) -> Context {
        let curves = s.toneCurve
        let parametric = curves.parametric
        let parametricActive = parametric != ParametricCurve()
        let pointsActive = CurveChannel.allCases.contains { curves[$0] != ToneCurveSettings.linear }

        var curveR = identityTable()
        var curveG = identityTable()
        var curveB = identityTable()
        if parametricActive || pointsActive {
            let param = parametricTable(parametric)
            let master = sampleCurve(curves[.rgb], count: tableSize)
            let red = sampleCurve(curves[.red], count: tableSize)
            let green = sampleCurve(curves[.green], count: tableSize)
            let blue = sampleCurve(curves[.blue], count: tableSize)
            func compose(_ channel: [Float]) -> [Float] {
                (0..<tableSize).map { index in
                    let x = Float(index) / Float(tableSize - 1)
                    return lookup(master, lookup(channel, lookup(param, x)))
                }
            }
            curveR = compose(red)
            curveG = compose(green)
            curveB = compose(blue)
        }

        let colors = HSLColor.allCases
        let hasHSL = s.hsl != HSLAdjustments()
        return Context(
            toneMap: toneTable(s),
            curveR: curveR, curveG: curveG, curveB: curveB,
            hueShift: colors.map { Float(s.hsl[$0, .hue] / 100 * 30) },
            satAdjust: colors.map { Float(s.hsl[$0, .saturation] / 100) },
            lumAdjust: colors.map { Float(s.hsl[$0, .luminance] / 100) },
            saturation: Float(s.saturation / 100),
            vibrance: Float(s.vibrance / 100),
            hasTone: s.contrast != 0 || s.highlights != 0 || s.shadows != 0
                || s.whites != 0 || s.blacks != 0 || s.dehaze != 0,
            hasSatVib: s.saturation != 0 || s.vibrance != 0,
            hasCurves: parametricActive || pointsActive,
            hasHSL: hasHSL,
            isBW: s.isBlackAndWhite
        )
    }

    // MARK: 1D tables

    private static func identityTable() -> [Float] {
        (0..<tableSize).map { Float($0) / Float(tableSize - 1) }
    }

    private static func toneTable(_ s: ColorLUTSettings) -> [Float] {
        let dehaze = s.dehaze / 100
        let blackPoint = -0.10 * s.blacks / 100 + 0.06 * dehaze
        let whitePoint = 1 - 0.12 * s.whites / 100
        let contrastAmount = 0.9 * min(max(s.contrast / 100 + 0.35 * dehaze, -1), 1)
        let shadowAmount = 0.30 * s.shadows / 100
        let highlightAmount = 0.30 * s.highlights / 100
        let range = max(whitePoint - blackPoint, 0.2)

        var table = [Float](repeating: 0, count: tableSize)
        var running: Double = 0
        for index in 0..<tableSize {
            let x = Double(index) / Double(tableSize - 1)
            let t = (x - blackPoint) / range
            let tc = min(max(t, 0), 1)
            var u = t - contrastAmount * sin(2 * .pi * tc) / (2 * .pi)
            u += shadowAmount * bump(u, center: 0.2, width: 0.2)
            u += highlightAmount * bump(u, center: 0.8, width: 0.2)
            running = max(running, min(max(u, 0), 1.2))   // keep monotonic
            table[index] = Float(running)
        }
        return table
    }

    private static func parametricTable(_ p: ParametricCurve) -> [Float] {
        let s1 = p.splitShadows / 100
        let s2 = p.splitMidtones / 100
        let s3 = p.splitHighlights / 100
        let regions: [(center: Double, width: Double, amount: Double)] = [
            (s1 / 2, max(s1 / 2, 0.05) * 0.9, p.shadows),
            ((s1 + s2) / 2, max((s2 - s1) / 2, 0.05) * 0.9, p.darks),
            ((s2 + s3) / 2, max((s3 - s2) / 2, 0.05) * 0.9, p.lights),
            ((s3 + 1) / 2, max((1 - s3) / 2, 0.05) * 0.9, p.highlights)
        ]
        var table = [Float](repeating: 0, count: tableSize)
        var running: Double = 0
        for index in 0..<tableSize {
            let x = Double(index) / Double(tableSize - 1)
            var y = x
            for region in regions {
                y += 0.12 * region.amount / 100 * bump(x, center: region.center, width: region.width)
            }
            running = max(running, min(max(y, 0), 1))
            table[index] = Float(running)
        }
        return table
    }

    /// Monotone cubic (Fritsch–Carlson) sampling of a point curve.
    private static func sampleCurve(_ input: [CurvePoint], count: Int) -> [Float] {
        let pts = ToneCurveSettings.sanitized(input)
        let n = pts.count
        var h = [Double]()
        var delta = [Double]()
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
            m[0] = endSlope(h[0], h[1], delta[0], delta[1])
            m[n - 1] = endSlope(h[n - 2], h[n - 3], delta[n - 2], delta[n - 3])
        }

        var table = [Float](repeating: 0, count: count)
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
            table[k] = Float(min(max(y, 0), 1))
        }
        return table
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

    // MARK: Small math helpers

    private static func bump(_ x: Double, center: Double, width: Double) -> Double {
        let d = (x - center) / width
        return exp(-d * d)
    }

    private static func lookup(_ table: [Float], _ x: Float) -> Float {
        let position = min(max(x, 0), 1) * Float(table.count - 1)
        let i = Int(position)
        let j = min(i + 1, table.count - 1)
        let f = position - Float(i)
        return table[i] * (1 - f) + table[j] * f
    }

    private static func smooth(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func bandWeights(_ hue: Float) -> (Int, Int, Float) {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        for i in 0..<bandCenters.count {
            let lo = bandCenters[i]
            let hi = i == bandCenters.count - 1 ? 360 : bandCenters[i + 1]
            if h >= lo && h < hi {
                return (i, (i + 1) % bandCenters.count, (h - lo) / (hi - lo))
            }
        }
        return (0, 1, 0)
    }

    private static func rgbToHSV(_ c: SIMD3<Float>) -> (h: Float, s: Float, v: Float) {
        let mx = max(c.x, max(c.y, c.z))
        let mn = min(c.x, min(c.y, c.z))
        let d = mx - mn
        var h: Float = 0
        if d > 1e-6 {
            if mx == c.x {
                h = 60 * ((c.y - c.z) / d).truncatingRemainder(dividingBy: 6)
            } else if mx == c.y {
                h = 60 * ((c.z - c.x) / d + 2)
            } else {
                h = 60 * ((c.x - c.y) / d + 4)
            }
            if h < 0 { h += 360 }
        }
        return (h, mx > 1e-6 ? d / mx : 0, mx)
    }

    private static func hsvToRGB(_ h: Float, _ s: Float, _ v: Float) -> SIMD3<Float> {
        let hh = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let i = Int(hh)
        let f = hh - Float(i)
        let p = v * (1 - s)
        let q = v * (1 - s * f)
        let t = v * (1 - s * (1 - f))
        switch i {
        case 0: return SIMD3<Float>(v, t, p)
        case 1: return SIMD3<Float>(q, v, p)
        case 2: return SIMD3<Float>(p, v, t)
        case 3: return SIMD3<Float>(p, q, v)
        case 4: return SIMD3<Float>(t, p, v)
        default: return SIMD3<Float>(v, p, q)
        }
    }
}
