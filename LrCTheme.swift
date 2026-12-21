//
//  LrCTheme.swift
//  LrPad — Phase 5
//
//  Lightroom Classic dark-grey palette, type scale and reusable chrome:
//  section headers, toggle chips and panel backgrounds. Every view in the app
//  takes its colours from here so the workspace stays visually consistent.
//

import SwiftUI

// MARK: - Colour helpers

extension Color {
    /// `Color(hex: 0x1E1E1E)`. The alpha is separate so overlays stay readable in code.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

// MARK: - Palette & type

enum LrCTheme {

    // Surfaces (from the LrC spec)
    static let canvas = Color(hex: 0x1E1E1E)
    static let panel = Color(hex: 0x262626)
    static let header = Color(hex: 0x323232)
    static let border = Color(hex: 0x141414)
    static let fieldBackground = Color(hex: 0x1A1A1A)
    static let chipIdle = Color(hex: 0x3A3A3A)
    static let chipSelected = Color(hex: 0x5A5A5A)

    // Text
    static let textPrimary = Color(hex: 0xD7D7D7)
    static let textSecondary = Color(hex: 0x9A9A9A)
    static let textDisabled = Color(hex: 0x5C5C5C)

    // Sliders & accents
    static let sliderTrack = Color(hex: 0x3A3A3A)
    static let sliderFill = Color(hex: 0x8C8C8C)
    static let sliderFillActive = Color(hex: 0xB8B8B8)
    static let accent = Color(hex: 0x3B7FD9)

    // Ratings, flags and overlays
    static let starFilled = Color(hex: 0xE8C547)
    static let starEmpty = Color(hex: 0x4A4A4A)
    static let flagPick = Color(hex: 0xE0E0E0)
    static let flagReject = Color(hex: 0xD9534F)
    static let infoOverlay = Color.black.opacity(0.65)

    /// Typography: SF Pro at LrC's 11–12 pt scale. Numeric readouts use monospaced digits.
    static func font(_ size: CGFloat = 11, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func numeric(_ size: CGFloat = 11, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default).monospacedDigit()
    }
}

// MARK: - Section header (accordion)

struct LrCSectionHeader: View {
    let title: String
    @Binding var isExpanded: Bool
    var onReset: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(LrCTheme.textSecondary)
                        .frame(width: 10)
                    Text(title)
                        .font(LrCTheme.font(11, weight: .semibold))
                        .foregroundStyle(LrCTheme.textPrimary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onReset {
                Button("Reset", action: onReset)
                    .font(LrCTheme.font(10))
                    .foregroundStyle(LrCTheme.textSecondary)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(LrCTheme.header)
        .overlay(alignment: .bottom) {
            Rectangle().fill(LrCTheme.border).frame(height: 1)
        }
    }
}

// MARK: - Toggle chip (module switcher, tool strip, zoom picker)

struct LrCChip: View {
    let title: String
    var systemImage: String? = nil
    let isOn: Bool
    var shortcut: KeyEquivalent? = nil
    var modifiers: EventModifiers = []
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 10, weight: .medium))
                }
                Text(title).font(LrCTheme.font(11, weight: isOn ? .semibold : .regular))
            }
            .foregroundStyle(isOn ? LrCTheme.textPrimary : LrCTheme.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 3)
                    .fill(isOn ? LrCTheme.chipSelected : LrCTheme.chipIdle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(LrCTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .applyShortcut(shortcut, modifiers: modifiers)
    }
}

private extension View {
    /// Attaches a keyboard shortcut only when one is supplied.
    @ViewBuilder
    func applyShortcut(_ key: KeyEquivalent?, modifiers: EventModifiers) -> some View {
        if let key {
            self.keyboardShortcut(key, modifiers: modifiers)
        } else {
            self
        }
    }
}

// MARK: - Panel container

struct LrCPanel<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .background(LrCTheme.panel)
            .overlay(alignment: .leading) {
                Rectangle().fill(LrCTheme.border).frame(width: 1)
            }
    }
}
