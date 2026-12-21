//
//  EditState.swift
//  LrPad — Phase 1
//
//  Pure value-type description of every non-destructive Develop adjustment.
//  No UI, Metal or Core Image imports: this type is persisted to JSON sidecars,
//  diffed for undo/redo, and consumed by the render pipeline.
//

import Foundation
import CoreGraphics

// MARK: - Root

struct EditState: Codable, Equatable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = EditState.currentSchemaVersion
    var basic = BasicAdjustments()
    var toneCurve = ToneCurveSettings()
    var hsl = HSLAdjustments()
    var detail = DetailAdjustments()
    var lensEffects = LensEffects()
    var crop = CropSettings()
    var healSpots: [HealSpot] = []
    var masks: [LocalMask] = []
    var appliedPresetID: String?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, basic, toneCurve, hsl, detail, lensEffects, crop, healSpots, masks, appliedPresetID
    }

    // Tolerant decoding: any missing section falls back to defaults so older
    // sidecars keep loading after new adjustment groups are added.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? EditState.currentSchemaVersion
        basic = try c.decodeIfPresent(BasicAdjustments.self, forKey: .basic) ?? BasicAdjustments()
        toneCurve = try c.decodeIfPresent(ToneCurveSettings.self, forKey: .toneCurve) ?? ToneCurveSettings()
        hsl = try c.decodeIfPresent(HSLAdjustments.self, forKey: .hsl) ?? HSLAdjustments()
        detail = try c.decodeIfPresent(DetailAdjustments.self, forKey: .detail) ?? DetailAdjustments()
        lensEffects = try c.decodeIfPresent(LensEffects.self, forKey: .lensEffects) ?? LensEffects()
        crop = try c.decodeIfPresent(CropSettings.self, forKey: .crop) ?? CropSettings()
        healSpots = try c.decodeIfPresent([HealSpot].self, forKey: .healSpots) ?? []
        masks = try c.decodeIfPresent([LocalMask].self, forKey: .masks) ?? []
        appliedPresetID = try c.decodeIfPresent(String.self, forKey: .appliedPresetID)
    }

    /// True when the photo has no edits at all (used for the "edited" badge).
    var isDefault: Bool {
        basic == BasicAdjustments()
            && toneCurve == ToneCurveSettings()
            && hsl == HSLAdjustments()
            && detail == DetailAdjustments()
            && lensEffects == LensEffects()
            && crop == CropSettings()
            && healSpots.isEmpty
            && masks.isEmpty
    }

    /// Builds a state by mutating defaults. Handy for presets and tests.
    static func make(_ configure: (inout EditState) -> Void) -> EditState {
        var state = EditState()
        configure(&state)
        return state
    }
}

// MARK: - Slider addressing (single source of truth for ranges & defaults)

/// Every scalar slider in the Develop panels. The UI iterates these; the model
/// reads/writes through `EditState` subscript so ranges are always clamped.
enum AdjustmentKey: String, CaseIterable, Identifiable, Sendable {
    // Basic
    case temperature, tint, exposure, contrast, highlights, shadows, whites, blacks
    case texture, clarity, dehaze, vibrance, saturation
    // Detail
    case sharpenAmount, sharpenRadius, sharpenDetail, sharpenMasking
    case noiseLuminance, noiseColor
    // Lens corrections & effects
    case vignetteAmount, vignetteMidpoint, vignetteFeather

    var id: String { rawValue }

    enum Panel: Sendable { case basic, detail, lensEffects }

    var panel: Panel {
        switch self {
        case .temperature, .tint, .exposure, .contrast, .highlights, .shadows, .whites, .blacks,
             .texture, .clarity, .dehaze, .vibrance, .saturation:
            return .basic
        case .sharpenAmount, .sharpenRadius, .sharpenDetail, .sharpenMasking, .noiseLuminance, .noiseColor:
            return .detail
        case .vignetteAmount, .vignetteMidpoint, .vignetteFeather:
            return .lensEffects
        }
    }

    static func keys(in panel: Panel) -> [AdjustmentKey] {
        allCases.filter { $0.panel == panel }
    }

    var title: String {
        switch self {
        case .temperature: return "Temp"
        case .tint: return "Tint"
        case .exposure: return "Exposure"
        case .contrast: return "Contrast"
        case .highlights: return "Highlights"
        case .shadows: return "Shadows"
        case .whites: return "Whites"
        case .blacks: return "Blacks"
        case .texture: return "Texture"
        case .clarity: return "Clarity"
        case .dehaze: return "Dehaze"
        case .vibrance: return "Vibrance"
        case .saturation: return "Saturation"
        case .sharpenAmount: return "Amount"
        case .sharpenRadius: return "Radius"
        case .sharpenDetail: return "Detail"
        case .sharpenMasking: return "Masking"
        case .noiseLuminance: return "Luminance"
        case .noiseColor: return "Color"
        case .vignetteAmount: return "Amount"
        case .vignetteMidpoint: return "Midpoint"
        case .vignetteFeather: return "Feather"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .temperature: return 2000...50000
        case .tint: return -150...150
        case .exposure: return -5...5
        case .contrast, .highlights, .shadows, .whites, .blacks,
             .texture, .clarity, .dehaze, .vibrance, .saturation, .vignetteAmount:
            return -100...100
        case .sharpenAmount: return 0...150
        case .sharpenRadius: return 0.5...3.0
        case .sharpenDetail, .sharpenMasking, .noiseLuminance, .noiseColor,
             .vignetteMidpoint, .vignetteFeather:
            return 0...100
        }
    }

    /// Default value. For `.temperature` this is only a display fallback:
    /// the real default is "As Shot" (stored as `nil`).
    var defaultValue: Double {
        switch self {
        case .temperature: return 5500
        case .sharpenAmount: return 40
        case .sharpenRadius: return 1.0
        case .sharpenDetail: return 25
        case .noiseColor: return 25
        case .vignetteMidpoint, .vignetteFeather: return 50
        default: return 0
        }
    }

    var step: Double {
        switch self {
        case .exposure: return 0.01
        case .sharpenRadius: return 0.1
        default: return 1
        }
    }

    var fractionDigits: Int {
        switch self {
        case .exposure: return 2
        case .sharpenRadius: return 1
        default: return 0
        }
    }

    /// Bipolar sliders show a leading "+" for positive values, like LrC.
    var isSigned: Bool {
        switch self {
        case .tint, .exposure, .contrast, .highlights, .shadows, .whites, .blacks,
             .texture, .clarity, .dehaze, .vibrance, .saturation, .vignetteAmount:
            return true
        default:
            return false
        }
    }

    func clamped(_ value: Double) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// Numeric readout shown to the right of the slider label.
    func displayString(for value: Double) -> String {
        let epsilon = 0.5 * pow(10, -Double(fractionDigits))
        let v = abs(value) < epsilon ? 0 : value
        let text = String(format: "%.\(fractionDigits)f", v)
        return isSigned && v > 0 ? "+" + text : text
    }
}

extension EditState {
    subscript(_ key: AdjustmentKey) -> Double {
        get {
            switch key {
            case .temperature: return basic.whiteBalance.temperature ?? AdjustmentKey.temperature.defaultValue
            case .tint: return basic.whiteBalance.tint ?? AdjustmentKey.tint.defaultValue
            case .exposure: return basic.exposure
            case .contrast: return basic.contrast
            case .highlights: return basic.highlights
            case .shadows: return basic.shadows
            case .whites: return basic.whites
            case .blacks: return basic.blacks
            case .texture: return basic.texture
            case .clarity: return basic.clarity
            case .dehaze: return basic.dehaze
            case .vibrance: return basic.vibrance
            case .saturation: return basic.saturation
            case .sharpenAmount: return detail.sharpenAmount
            case .sharpenRadius: return detail.sharpenRadius
            case .sharpenDetail: return detail.sharpenDetail
            case .sharpenMasking: return detail.sharpenMasking
            case .noiseLuminance: return detail.noiseLuminance
            case .noiseColor: return detail.noiseColor
            case .vignetteAmount: return lensEffects.vignetteAmount
            case .vignetteMidpoint: return lensEffects.vignetteMidpoint
            case .vignetteFeather: return lensEffects.vignetteFeather
            }
        }
        set {
            let v = key.clamped(newValue)
            switch key {
            case .temperature: basic.whiteBalance.temperature = v
            case .tint: basic.whiteBalance.tint = v
            case .exposure: basic.exposure = v
            case .contrast: basic.contrast = v
            case .highlights: basic.highlights = v
            case .shadows: basic.shadows = v
            case .whites: basic.whites = v
            case .blacks: basic.blacks = v
            case .texture: basic.texture = v
            case .clarity: basic.clarity = v
            case .dehaze: basic.dehaze = v
            case .vibrance: basic.vibrance = v
            case .saturation: basic.saturation = v
            case .sharpenAmount: detail.sharpenAmount = v
            case .sharpenRadius: detail.sharpenRadius = v
            case .sharpenDetail: detail.sharpenDetail = v
            case .sharpenMasking: detail.sharpenMasking = v
            case .noiseLuminance: detail.noiseLuminance = v
            case .noiseColor: detail.noiseColor = v
            case .vignetteAmount: lensEffects.vignetteAmount = v
            case .vignetteMidpoint: lensEffects.vignetteMidpoint = v
            case .vignetteFeather: lensEffects.vignetteFeather = v
            }
        }
    }

    /// Double-click-to-reset behaviour. Temp/Tint return to "As Shot".
    mutating func reset(_ key: AdjustmentKey) {
        switch key {
        case .temperature: basic.whiteBalance.temperature = nil
        case .tint: basic.whiteBalance.tint = nil
        default: self[key] = key.defaultValue
        }
    }

    func isModified(_ key: AdjustmentKey) -> Bool {
        switch key {
        case .temperature: return basic.whiteBalance.temperature != nil
        case .tint: return basic.whiteBalance.tint != nil
        default: return self[key] != key.defaultValue
        }
    }
}

// MARK: - Basic

struct BasicAdjustments: Codable, Equatable, Hashable, Sendable {
    enum Treatment: String, Codable, Sendable { case color, blackAndWhite }

    var treatment: Treatment = .color
    var whiteBalance = WhiteBalance()
    var exposure: Double = 0       // EV, -5...+5
    var contrast: Double = 0       // -100...100
    var highlights: Double = 0
    var shadows: Double = 0
    var whites: Double = 0
    var blacks: Double = 0
    var texture: Double = 0
    var clarity: Double = 0
    var dehaze: Double = 0
    var vibrance: Double = 0
    var saturation: Double = 0
}

/// `nil` means "As Shot": the decoder supplies the camera's own value.
/// The eyedropper simply writes concrete values into both fields.
struct WhiteBalance: Codable, Equatable, Hashable, Sendable {
    var temperature: Double?   // Kelvin, 2000...50000
    var tint: Double?          // -150...150
    var isAsShot: Bool { temperature == nil && tint == nil }
}

// MARK: - Tone curve

struct CurvePoint: Codable, Equatable, Hashable, Sendable {
    var x: Double   // 0...1 input
    var y: Double   // 0...1 output
}

enum CurveChannel: String, CaseIterable, Codable, Sendable {
    case rgb, red, green, blue
}

struct ParametricCurve: Codable, Equatable, Hashable, Sendable {
    var highlights: Double = 0    // -100...100
    var lights: Double = 0
    var darks: Double = 0
    var shadows: Double = 0
    var splitShadows: Double = 25      // region dividers, 0...100
    var splitMidtones: Double = 50
    var splitHighlights: Double = 75
}

struct ToneCurveSettings: Codable, Equatable, Hashable, Sendable {
    static let linear: [CurvePoint] = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
    static let minPointSpacing = 0.01

    var parametric = ParametricCurve()
    private(set) var rgbPoints: [CurvePoint] = ToneCurveSettings.linear
    private(set) var redPoints: [CurvePoint] = ToneCurveSettings.linear
    private(set) var greenPoints: [CurvePoint] = ToneCurveSettings.linear
    private(set) var bluePoints: [CurvePoint] = ToneCurveSettings.linear

    /// Reading returns stored points; writing sanitizes (clamp, sort, pin end
    /// points to x = 0 and x = 1, enforce minimum spacing).
    subscript(_ channel: CurveChannel) -> [CurvePoint] {
        get {
            switch channel {
            case .rgb: return rgbPoints
            case .red: return redPoints
            case .green: return greenPoints
            case .blue: return bluePoints
            }
        }
        set {
            let clean = Self.sanitized(newValue)
            switch channel {
            case .rgb: rgbPoints = clean
            case .red: redPoints = clean
            case .green: greenPoints = clean
            case .blue: bluePoints = clean
            }
        }
    }

    static func sanitized(_ input: [CurvePoint]) -> [CurvePoint] {
        let pts = input
            .map { CurvePoint(x: min(max($0.x, 0), 1), y: min(max($0.y, 0), 1)) }
            .sorted { $0.x < $1.x }
        guard pts.count >= 2, var first = pts.first, var last = pts.last else { return linear }
        first.x = 0
        last.x = 1
        var result = [first]
        for p in pts.dropFirst().dropLast()
        where p.x - result[result.count - 1].x >= minPointSpacing && last.x - p.x >= minPointSpacing {
            result.append(p)
        }
        result.append(last)
        return result
    }
}

// MARK: - HSL

enum HSLColor: Int, CaseIterable, Codable, Identifiable, Sendable {
    case red, orange, yellow, green, aqua, blue, purple, magenta

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .aqua: return "Aqua"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .magenta: return "Magenta"
        }
    }

    /// Hue-wheel centre in degrees; the Metal HSL kernel builds its bands around these.
    var hueCenterDegrees: Double {
        switch self {
        case .red: return 0
        case .orange: return 30
        case .yellow: return 60
        case .green: return 120
        case .aqua: return 180
        case .blue: return 240
        case .purple: return 270
        case .magenta: return 300
        }
    }
}

enum HSLChannel: String, CaseIterable, Codable, Sendable {
    case hue, saturation, luminance
}

struct HSLBand: Codable, Equatable, Hashable, Sendable {
    var hue: Double = 0          // -100...100
    var saturation: Double = 0
    var luminance: Double = 0
}

struct HSLAdjustments: Codable, Equatable, Hashable, Sendable {
    /// Always exactly `HSLColor.allCases.count` entries, indexed by `HSLColor.rawValue`.
    private(set) var bands: [HSLBand] = Array(repeating: HSLBand(), count: HSLColor.allCases.count)

    init() {}

    private enum CodingKeys: String, CodingKey { case bands }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var decoded = try c.decodeIfPresent([HSLBand].self, forKey: .bands) ?? []
        let n = HSLColor.allCases.count
        if decoded.count < n {
            decoded += Array(repeating: HSLBand(), count: n - decoded.count)
        } else if decoded.count > n {
            decoded = Array(decoded.prefix(n))
        }
        bands = decoded
    }

    subscript(_ color: HSLColor) -> HSLBand {
        bands[color.rawValue]
    }

    subscript(_ color: HSLColor, _ channel: HSLChannel) -> Double {
        get {
            let band = bands[color.rawValue]
            switch channel {
            case .hue: return band.hue
            case .saturation: return band.saturation
            case .luminance: return band.luminance
            }
        }
        set {
            let v = min(max(newValue, -100), 100)
            switch channel {
            case .hue: bands[color.rawValue].hue = v
            case .saturation: bands[color.rawValue].saturation = v
            case .luminance: bands[color.rawValue].luminance = v
            }
        }
    }
}

// MARK: - Detail

struct AIDenoiseRecord: Codable, Equatable, Hashable, Sendable {
    var amount: Double              // 0...100 blend with original
    var modelIdentifier: String     // e.g. "fallback.bilateral-wavelet" or "NAFNet-width32"
    var outputFileName: String?     // derived .dng/.tiff stored next to the original, if any
    var createdAt: Date
}

struct DetailAdjustments: Codable, Equatable, Hashable, Sendable {
    var sharpenAmount: Double = AdjustmentKey.sharpenAmount.defaultValue
    var sharpenRadius: Double = AdjustmentKey.sharpenRadius.defaultValue
    var sharpenDetail: Double = AdjustmentKey.sharpenDetail.defaultValue
    var sharpenMasking: Double = AdjustmentKey.sharpenMasking.defaultValue
    var noiseLuminance: Double = AdjustmentKey.noiseLuminance.defaultValue
    var noiseColor: Double = AdjustmentKey.noiseColor.defaultValue
    var aiDenoise: AIDenoiseRecord?
}

// MARK: - Lens corrections & effects

struct LensEffects: Codable, Equatable, Hashable, Sendable {
    var vignetteAmount: Double = AdjustmentKey.vignetteAmount.defaultValue
    var vignetteMidpoint: Double = AdjustmentKey.vignetteMidpoint.defaultValue
    var vignetteFeather: Double = AdjustmentKey.vignetteFeather.defaultValue
    var removeChromaticAberration: Bool = false
}

// MARK: - Crop & straighten

struct NormalizedPoint: Codable, Equatable, Hashable, Sendable {
    var x: Double
    var y: Double
}

struct NormalizedRect: Codable, Equatable, Hashable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    init(_ rect: CGRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y),
                  width: Double(rect.size.width), height: Double(rect.size.height))
    }
}

enum CropAspect: String, CaseIterable, Codable, Identifiable, Sendable {
    case original, ratio16x9, ratio4x5, square, free

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "Original"
        case .ratio16x9: return "16:9"
        case .ratio4x5: return "4:5"
        case .square: return "1:1"
        case .free: return "Free"
        }
    }
}

struct CropSettings: Codable, Equatable, Hashable, Sendable {
    static let angleRange: ClosedRange<Double> = -45...45

    /// Crop window in unrotated, oriented-image space (0...1 on both axes).
    var rect: NormalizedRect = .full
    /// Straighten angle in degrees (positive = clockwise).
    var angle: Double = 0
    var aspect: CropAspect = .original
    /// Swaps width/height of the locked ratio (landscape <-> portrait).
    var swapsOrientation: Bool = false
    /// Additional 90° clockwise turns, 0...3.
    var quarterTurns: Int = 0

    var isIdentity: Bool { rect == .full && angle == 0 && quarterTurns == 0 }

    mutating func setAngle(_ degrees: Double) {
        angle = min(max(degrees, Self.angleRange.lowerBound), Self.angleRange.upperBound)
    }

    /// Width / height of the locked ratio, or `nil` for `.free`.
    func aspectRatio(imageAspect: Double) -> Double? {
        let base: Double?
        switch aspect {
        case .original: base = imageAspect
        case .ratio16x9: base = 16.0 / 9.0
        case .ratio4x5: base = 4.0 / 5.0
        case .square: base = 1
        case .free: base = nil
        }
        guard let ratio = base, ratio > 0 else { return nil }
        return swapsOrientation ? 1 / ratio : ratio
    }
}

// MARK: - Local edits

struct HealSpot: Codable, Equatable, Hashable, Identifiable, Sendable {
    enum Mode: String, Codable, Sendable { case heal, clone }

    var id = UUID()
    var mode: Mode = .heal
    var target: NormalizedPoint
    var source: NormalizedPoint
    var radius: Double = 0.02      // fraction of the image's short edge
    var feather: Double = 50       // 0...100
    var opacity: Double = 100      // 0...100
}

struct LocalAdjustments: Codable, Equatable, Hashable, Sendable {
    var exposure: Double = 0       // EV
    var contrast: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var saturation: Double = 0
    var clarity: Double = 0
    var texture: Double = 0
    var dehaze: Double = 0

    var isNeutral: Bool { self == LocalAdjustments() }
}

struct LocalMask: Codable, Equatable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case linearGradient, radialGradient }

    var id = UUID()
    var name: String = "Mask"
    var kind: Kind = .radialGradient
    var center = NormalizedPoint(x: 0.5, y: 0.5)
    /// Radial: ellipse radii. Linear: `radiusY` is the half-width of the transition band.
    var radiusX: Double = 0.25
    var radiusY: Double = 0.25
    var angle: Double = 0          // degrees
    var feather: Double = 50       // 0...100
    var invert: Bool = false
    var isEnabled: Bool = true
    var adjustments = LocalAdjustments()
}

// MARK: - Presets

struct EditPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let group: String
    let state: EditState

    /// Applies tone/colour/detail settings but preserves per-photo geometry,
    /// local edits, white balance and any AI denoise result.
    func applied(to current: EditState) -> EditState {
        var result = state
        result.crop = current.crop
        result.healSpots = current.healSpots
        result.masks = current.masks
        result.basic.whiteBalance = current.basic.whiteBalance
        result.detail.aiDenoise = current.detail.aiDenoise
        result.appliedPresetID = id
        return result
    }

    static let builtIn: [EditPreset] = [
        EditPreset(id: "builtin.sony-neutral", name: "Sony Neutral", group: "Sony a6700",
                   state: .make { s in
                       s[.contrast] = 5
                       s[.highlights] = -20
                       s[.shadows] = 15
                       s[.vibrance] = 10
                   }),
        EditPreset(id: "builtin.wildlife-crisp", name: "Wildlife Crisp", group: "Sony a6700",
                   state: .make { s in
                       s[.contrast] = 10
                       s[.highlights] = -30
                       s[.shadows] = 25
                       s[.texture] = 20
                       s[.clarity] = 15
                       s[.dehaze] = 8
                       s[.vibrance] = 12
                       s[.sharpenAmount] = 60
                       s[.sharpenRadius] = 0.9
                       s[.sharpenDetail] = 35
                       s[.sharpenMasking] = 20
                   }),
        EditPreset(id: "builtin.high-iso-clean", name: "High-ISO Clean", group: "Sony a6700",
                   state: .make { s in
                       s[.shadows] = 10
                       s[.texture] = -5
                       s[.noiseLuminance] = 35
                       s[.noiseColor] = 40
                       s[.sharpenAmount] = 30
                       s[.sharpenMasking] = 40
                   }),
        EditPreset(id: "builtin.bw-contrast", name: "B&W Contrast", group: "Black & White",
                   state: .make { s in
                       s.basic.treatment = .blackAndWhite
                       s[.contrast] = 30
                       s[.highlights] = -10
                       s[.whites] = 15
                       s[.blacks] = -15
                       s[.clarity] = 20
                   })
    ]
}
