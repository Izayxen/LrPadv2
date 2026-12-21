//
//  DevelopPanelsView.swift
//  LrPad — Phase 6
//
//  Right-hand adjustment panels for the Develop module. Five accordion sections:
//    Basic · Tone Curve (ToneCurveView) · HSL / Color · Detail · Lens Effects
//  Every control writes through the `edit` binding as one whole EditState per
//  change, so the store updates the index and queues a single sidecar save.
//  Double-click any slider to reset it. Temp and Tint reset to As Shot.
//

import SwiftUI

// MARK: - Formatting

enum LrCFormat {
    static func signed(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        if rounded == 0 { return "0" }
        return rounded > 0 ? "+\(rounded)" : "\(rounded)"
    }

    static func plain(_ value: Double) -> String {
        "\(Int(value.rounded()))"
    }
}

// MARK: - Panels

struct DevelopPanelsView: View {
    @Binding var edit: EditState
    let hasAIDenoise: Bool
    let isDenoising: Bool
    let onAIDenoise: () -> Void
    let onRemoveAIDenoise: () -> Void

    @State private var basicOpen = true
    @State private var toneOpen = true
    @State private var hslOpen = false
    @State private var detailOpen = true
    @State private var lensOpen = false
    @State private var hslColor: HSLColor = .red

    private static let basicToneKeys: [AdjustmentKey] =
        AdjustmentKey.keys(in: .basic).filter { $0 != .temperature && $0 != .tint }

    var body: some View {
        VStack(spacing: 0) {
            basicSection
            toneSection
            hslSection
            detailSection
            lensSection
        }
    }

    // MARK: Editing plumbing

    /// Applies one or more changes as a single write, so the store saves once.
    private func mutate(_ change: (inout EditState) -> Void) {
        var copy = edit
        change(&copy)
        edit = copy
    }

    private func binding(_ key: AdjustmentKey) -> Binding<Double> {
        Binding(get: { edit[key] },
                set: { value in mutate { $0[key] = value } })
    }

    private func hslBinding(_ color: HSLColor, _ channel: HSLChannel) -> Binding<Double> {
        Binding(get: { edit.hsl[color, channel] },
                set: { value in mutate { $0.hsl[color, channel] = value } })
    }

    private var toneCurveBinding: Binding<ToneCurveSettings> {
        Binding(get: { edit.toneCurve },
                set: { value in mutate { $0.toneCurve = value } })
    }

    private func resetBasic() {
        mutate { state in
            for key in AdjustmentKey.keys(in: .basic) { state.reset(key) }
            state.basic.treatment = .color
        }
    }

    private func resetDetail() {
        mutate { state in
            for key in AdjustmentKey.keys(in: .detail) { state.reset(key) }
        }
    }

    private func resetLens() {
        mutate { state in
            for key in AdjustmentKey.keys(in: .lensEffects) { state.reset(key) }
            state.lensEffects.removeChromaticAberration = false
        }
    }

    // MARK: Section chrome

    private func section<Content: View>(_ title: String,
                                        isOpen: Binding<Bool>,
                                        onReset: @escaping () -> Void,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            LrCSectionHeader(title: title, isExpanded: isOpen, onReset: onReset)
            if isOpen.wrappedValue {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func subheading(_ text: String) -> some View {
        Text(text)
            .font(LrCTheme.font(10, weight: .semibold))
            .foregroundStyle(LrCTheme.textSecondary)
            .padding(.top, 4)
    }

    // MARK: Basic

    private var basicSection: some View {
        let isBlackAndWhite = edit.basic.treatment == .blackAndWhite
        return section("Basic", isOpen: $basicOpen, onReset: resetBasic) {
            whiteBalanceRow
            whiteBalanceSlider(.temperature)
            whiteBalanceSlider(.tint)
            ForEach(Self.basicToneKeys) { key in
                slider(key)
            }
            LrCChip(title: "Black & White",
                    systemImage: "circle.lefthalf.filled",
                    isOn: isBlackAndWhite) {
                mutate { $0.basic.treatment = isBlackAndWhite ? .color : .blackAndWhite }
            }
        }
    }

    private var whiteBalanceRow: some View {
        HStack(spacing: 4) {
            Text("White Balance")
                .font(LrCTheme.font(11))
                .foregroundStyle(LrCTheme.textSecondary)
            Spacer(minLength: 0)
            LrCChip(title: "As Shot", isOn: edit.basic.whiteBalance.isAsShot) {
                mutate { state in
                    state.reset(.temperature)
                    state.reset(.tint)
                }
            }
            // Eyedropper is listed in the layout but not wired yet, per the spec.
            LrCChip(title: "", systemImage: "eyedropper", isOn: false) {}
                .disabled(true)
                .accessibilityLabel("White balance eyedropper, not yet available")
        }
    }

    private func whiteBalanceSlider(_ key: AdjustmentKey) -> some View {
        let asShot = edit.basic.whiteBalance.isAsShot
        return LrCSlider(
            title: key.title,
            value: binding(key),
            range: key.range,
            step: key.step,
            isBipolar: key.isSigned,
            display: { value in asShot ? "As Shot" : key.displayString(for: value) },
            onReset: { mutate { $0.reset(key) } }
        )
    }

    // MARK: Tone curve

    private var toneSection: some View {
        section("Tone Curve",
                isOpen: $toneOpen,
                onReset: { mutate { $0.toneCurve = ToneCurveSettings() } }) {
            ToneCurveView(settings: toneCurveBinding)
        }
    }

    // MARK: HSL / Colour

    private var hslSection: some View {
        section("HSL / Color",
                isOpen: $hslOpen,
                onReset: { mutate { $0.hsl = HSLAdjustments() } }) {
            Picker("Colour", selection: $hslColor) {
                ForEach(HSLColor.allCases) { color in
                    Text(color.shortLabel).tag(color)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            hslSliders(for: hslColor)
        }
    }

    private func hslSliders(for color: HSLColor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(color.title)
                    .font(LrCTheme.font(11, weight: .semibold))
                Spacer(minLength: 0)
                Button("Reset \(color.title)") {
                    mutate { state in
                        for channel in HSLChannel.allCases { state.hsl[color, channel] = 0 }
                    }
                }
                .buttonStyle(.plain)
                .font(LrCTheme.font(10))
                .foregroundStyle(LrCTheme.textSecondary)
            }

            ForEach(HSLChannel.allCases, id: \.self) { channel in
                LrCSlider(
                    title: channel.panelLabel,
                    value: hslBinding(color, channel),
                    range: -100...100,
                    isBipolar: true,
                    display: LrCFormat.signed,
                    onReset: { mutate { $0.hsl[color, channel] = 0 } }
                )
            }
        }
    }

    // MARK: Detail

    private var detailSection: some View {
        section("Detail", isOpen: $detailOpen, onReset: resetDetail) {
            subheading("Sharpening")
            ForEach([AdjustmentKey.sharpenAmount, .sharpenRadius, .sharpenDetail, .sharpenMasking], id: \.self) { key in
                slider(key)
            }
            subheading("Noise Reduction")
            ForEach([AdjustmentKey.noiseLuminance, .noiseColor], id: \.self) { key in
                slider(key)
            }
            subheading("AI Denoise")
            aiDenoiseRow
        }
    }

    private var aiDenoiseRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isDenoising {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Denoising…")
                }
                .font(LrCTheme.font(11))
            }

            HStack(spacing: 4) {
                LrCChip(title: hasAIDenoise ? "Re-run" : "Run AI Denoise",
                        systemImage: "wand.and.stars",
                        isOn: false) {
                    onAIDenoise()
                }
                .disabled(isDenoising)

                if hasAIDenoise {
                    LrCChip(title: "Remove", systemImage: "trash", isOn: false) {
                        onRemoveAIDenoise()
                    }
                    .disabled(isDenoising)
                }
                Spacer(minLength: 0)
            }

            Text(hasAIDenoise
                 ? "Showing the denoised stack."
                 : "Denoises the RAW for cleaner high-ISO detail.")
                .font(LrCTheme.font(10))
                .foregroundStyle(LrCTheme.textSecondary)
        }
    }

    // MARK: Lens effects

    private var lensSection: some View {
        let removesCA = edit.lensEffects.removeChromaticAberration
        return section("Lens Effects", isOpen: $lensOpen, onReset: resetLens) {
            subheading("Vignetting")
            ForEach(AdjustmentKey.keys(in: .lensEffects), id: \.self) { key in
                slider(key)
            }
            subheading("Chromatic Aberration")
            LrCChip(title: "Remove CA", systemImage: "eye.slash", isOn: removesCA) {
                mutate { $0.lensEffects.removeChromaticAberration.toggle() }
            }
        }
    }

    // MARK: Slider factory

    private func slider(_ key: AdjustmentKey) -> some View {
        LrCSlider(
            title: key.title,
            value: binding(key),
            range: key.range,
            step: key.step,
            isBipolar: key.isSigned,
            display: key.displayString(for:),
            onReset: { mutate { $0.reset(key) } }
        )
    }
}

// MARK: - Labels for HSL

private extension HSLColor {
    /// Short enough for a segmented control with eight segments.
    var shortLabel: String {
        switch self {
        case .red: return "Red"
        case .orange: return "Org"
        case .yellow: return "Yel"
        case .green: return "Grn"
        case .aqua: return "Aqu"
        case .blue: return "Blu"
        case .purple: return "Pur"
        case .magenta: return "Mag"
        }
    }
}

private extension HSLChannel {
    var panelLabel: String {
        switch self {
        case .hue: return "Hue"
        case .saturation: return "Saturation"
        case .luminance: return "Luminance"
        }
    }
}

// MARK: - Slider

/// LrC-style horizontal slider. Bipolar sliders fill outward from zero; unipolar
/// sliders fill from the left edge. Dragging or tapping sets the value (snapped to
/// `step`), and double-tapping calls `onReset`.
struct LrCSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let isBipolar: Bool
    let display: (Double) -> String
    let onReset: () -> Void

    private static let trackHeight: CGFloat = 4
    private static let thumbWidth: CGFloat = 3
    private static let labelWidth: CGFloat = 78
    private static let readoutWidth: CGFloat = 56

    init(title: String,
         value: Binding<Double>,
         range: ClosedRange<Double>,
         step: Double = 1,
         isBipolar: Bool = false,
         display: @escaping (Double) -> String,
         onReset: @escaping () -> Void) {
        self.title = title
        self._value = value
        self.range = range
        self.step = step
        self.isBipolar = isBipolar
        self.display = display
        self.onReset = onReset
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(LrCTheme.font(11))
                .foregroundStyle(LrCTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: Self.labelWidth, alignment: .leading)

            GeometryReader { proxy in
                track(width: proxy.size.width)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { gesture in
                                value = valueAt(x: gesture.location.x, width: proxy.size.width)
                            }
                    )
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded { onReset() }
                    )
            }
            .frame(height: 18)

            Text(display(value))
                .font(LrCTheme.numeric(11))
                .foregroundStyle(LrCTheme.textPrimary)
                .lineLimit(1)
                .frame(width: Self.readoutWidth, alignment: .trailing)
        }
        .frame(height: 22)
    }

    private func track(width: CGFloat) -> some View {
        let fraction = CGFloat(normalized(value))
        let origin: CGFloat = isBipolar ? CGFloat(normalized(0)) : 0
        let left = min(origin, fraction) * width
        let fillWidth = abs(fraction - origin) * width

        return ZStack(alignment: .leading) {
            Rectangle()
                .fill(LrCTheme.sliderTrack)
                .frame(height: Self.trackHeight)
            Rectangle()
                .fill(LrCTheme.sliderFill)
                .frame(width: fillWidth, height: Self.trackHeight)
                .offset(x: left)
            Rectangle()
                .fill(LrCTheme.sliderFillActive)
                .frame(width: Self.thumbWidth, height: 14)
                .offset(x: fraction * width - Self.thumbWidth / 2)
        }
        .frame(width: width, height: 18)
    }

    private func normalized(_ input: Double) -> Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return min(max((input - range.lowerBound) / span, 0), 1)
    }

    private func valueAt(x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return value }
        let fraction = Double(min(max(x / width, 0), 1))
        let raw = range.lowerBound + fraction * (range.upperBound - range.lowerBound)
        let snapped = step > 0 ? (raw / step).rounded() * step : raw
        return min(max(snapped, range.lowerBound), range.upperBound)
    }
}
