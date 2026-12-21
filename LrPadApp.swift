//
//  LrPadApp.swift
//  LrPad — Phase 5
//
//  App entry point. Services are built once; if the catalog or the denoiser
//  cannot start, an error screen with a retry button is shown instead of crashing.
//

import SwiftUI

@main
struct LrPadApp: App {

    private enum Startup {
        case ready(LibraryStore)
        case failed(String)
    }

    @State private var startup: Startup

    init() {
        _startup = State(initialValue: Self.makeStartup())
    }

    private static func makeStartup() -> Startup {
        do {
            let catalog = try CatalogIndex()
            let denoiser = try AIDenoiseEngine()
            return .ready(LibraryStore(catalog: catalog,
                                       sidecar: SidecarManager(),
                                       engine: RAWDecodeEngine(),
                                       denoiser: denoiser))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch startup {
                case .ready(let library):
                    LrCWorkspaceView(library: library)
                case .failed(let message):
                    StartupErrorView(message: message) {
                        startup = Self.makeStartup()
                    }
                }
            }
            .preferredColorScheme(.dark)
            .tint(LrCTheme.accent)
        }
    }
}

// MARK: - Startup failure

struct StartupErrorView: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 34))
                .foregroundStyle(LrCTheme.flagReject)
            Text("LrPad could not start")
                .font(LrCTheme.font(16, weight: .semibold))
                .foregroundStyle(LrCTheme.textPrimary)
            Text(message)
                .font(LrCTheme.font(12))
                .foregroundStyle(LrCTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            LrCChip(title: "Try Again", systemImage: "arrow.clockwise", isOn: false, action: onRetry)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LrCTheme.canvas)
    }
}
