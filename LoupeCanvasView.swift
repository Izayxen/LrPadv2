//
//  LoupeCanvasView.swift
//  LrPad — Phase 5
//
//  The Develop loupe: a Metal-backed MTKView driven by DevelopRenderer, with
//    • pinch to zoom, two-finger pan, double-tap to toggle Fit / 100%
//    • compare modes (Before via backslash, or split view) passed in from the workspace
//    • the LrC-style translucent EXIF overlay (line 1: file | date | dimensions,
//      line 2: focal length | aperture | shutter | ISO), toggled with I
//  Single-finger touches are left free for the crop overlay.
//

import SwiftUI
import UIKit
import MetalKit

// MARK: - Public surface

struct LoupeCanvasView: View {
    let session: (any RAWDecodeSession)?
    let edit: EditState
    let metadata: CaptureMetadata?
    let fileName: String
    let compare: CompareMode
    let isCropEditing: Bool
    let showsInfoOverlay: Bool
    @Binding var viewState: LoupeViewState
    /// Fired once the renderer exists. Use it to attach `HistogramMonitor`.
    var onRendererReady: ((DevelopRenderer) -> Void)? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            LoupeMetalHost(
                session: session,
                edit: edit,
                compare: compare,
                isCropEditing: isCropEditing,
                viewState: $viewState,
                onRendererReady: onRendererReady
            )

            if showsInfoOverlay {
                LoupeInfoOverlay(metadata: metadata, fileName: fileName)
                    .padding(10)
                    .transition(.opacity)
            }
        }
        .background(LrCTheme.canvas)
        .clipped()
        .animation(.easeOut(duration: 0.12), value: showsInfoOverlay)
    }
}

// MARK: - EXIF overlay

struct LoupeInfoOverlay: View {
    let metadata: CaptureMetadata?
    let fileName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(metadata?.infoLine1(fileName: fileName) ?? fileName)
            if let line = metadata?.exposureLine, !line.isEmpty {
                Text(line)
            }
        }
        .font(.system(size: 12, weight: .regular))
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(LrCTheme.infoOverlay, in: RoundedRectangle(cornerRadius: 3))
        .allowsHitTesting(false)
    }
}

// MARK: - UIKit host

struct LoupeMetalHost: UIViewRepresentable {
    let session: (any RAWDecodeSession)?
    let edit: EditState
    let compare: CompareMode
    let isCropEditing: Bool
    @Binding var viewState: LoupeViewState
    var onRendererReady: ((DevelopRenderer) -> Void)?

    func makeCoordinator() -> LoupeGestureCoordinator {
        LoupeGestureCoordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero)
        view.isMultipleTouchEnabled = true
        view.clipsToBounds = true
        context.coordinator.attach(to: view)
        if let renderer = context.coordinator.renderer {
            onRendererReady?(renderer)
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        let binding = $viewState
        context.coordinator.onViewStateChange = { newState in
            binding.wrappedValue = newState
        }
        context.coordinator.apply(
            session: session,
            edit: edit,
            compare: compare,
            cropEditing: isCropEditing,
            zoom: viewState
        )
    }
}

// MARK: - Coordinator (owns the renderer and gestures)

@MainActor
final class LoupeGestureCoordinator: NSObject, UIGestureRecognizerDelegate {

    private(set) var renderer: DevelopRenderer?
    var onViewStateChange: ((LoupeViewState) -> Void)?

    private weak var view: MTKView?
    private var lastSessionID: ObjectIdentifier?
    private var lastEdit: EditState?

    private static let pinchRange = 0.25...8.0

    func attach(to view: MTKView) {
        self.view = view
        renderer = DevelopRenderer(view: view)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        view.addGestureRecognizer(pinch)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        view.addGestureRecognizer(pan)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
    }

    /// Pushes SwiftUI state into the renderer. Cheap when nothing changed.
    func apply(session: (any RAWDecodeSession)?,
               edit: EditState,
               compare: CompareMode,
               cropEditing: Bool,
               zoom: LoupeViewState) {
        guard let renderer else { return }

        let sessionID = session.map { ObjectIdentifier($0 as AnyObject) }
        if sessionID != lastSessionID {
            // setSession resets the renderer's zoom; the workspace resets the binding
            // when the asset changes, so the stale zoom is not pushed back here.
            lastSessionID = sessionID
            renderer.setSession(session, edit: edit)
        } else {
            if edit != lastEdit { renderer.update(edit: edit) }
            if renderer.viewState != zoom { renderer.viewState = zoom }
        }
        lastEdit = edit

        // These setters trigger an update on change, using the edit already set above.
        if renderer.compare != compare { renderer.compare = compare }
        if renderer.isCropEditing != cropEditing { renderer.isCropEditing = cropEditing }
    }

    // MARK: Gestures

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let renderer, gesture.state == .changed else { return }
        var state = renderer.viewState
        state.pinchScale = min(max(state.pinchScale * Double(gesture.scale), Self.pinchRange.lowerBound),
                               Self.pinchRange.upperBound)
        gesture.scale = 1
        commit(state)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let renderer, let view, gesture.state == .changed else { return }
        let translation = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)

        // UIKit points -> drawable pixels. Positive pan.y moves the image down.
        let factor = view.contentScaleFactor
        var state = renderer.viewState
        state.pan.x += translation.x * factor
        state.pan.y += translation.y * factor
        commit(state)
    }

    @objc private func handleDoubleTap() {
        guard let renderer else { return }
        var state = renderer.viewState
        state.mode = state.mode == .fit ? .oneToOne : .fit
        state.pinchScale = 1
        state.pan = .zero
        commit(state)
    }

    private func commit(_ state: LoupeViewState) {
        renderer?.viewState = state
        onViewStateChange?(state)
    }

    // Pinch and two-finger pan recognise together, and only with two fingers.
    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}
