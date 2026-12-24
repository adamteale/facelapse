import SwiftUI
import MetalKit
import FacelapseCore

struct PlayerMTKView: NSViewRepresentable {
    let renderer: TimelapseRenderer

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.delegate = renderer
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1)
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 60
        view.autoresizingMask = [.width, .height]
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {}
}