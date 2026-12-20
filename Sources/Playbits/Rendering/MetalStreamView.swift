import CoreVideo
import MetalKit
import SwiftUI

#if os(macOS)
struct MetalStreamView: NSViewRepresentable {
    let filterSettings: MetalFilterSettings
    let onRendererReady: (MetalVideoRenderer) -> Void

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.autoResizeDrawable = true
        view.autoresizingMask = [.width, .height]
        if let renderer = MetalVideoRenderer(mtkView: view) {
            renderer.settings = filterSettings
            context.coordinator.renderer = renderer
            DispatchQueue.main.async {
                onRendererReady(renderer)
            }
        }
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.renderer?.settings = filterSettings
        let screen = nsView.window?.screen ?? NSScreen.main
        if let maxFPS = screen?.maximumFramesPerSecond, maxFPS > 0 {
            context.coordinator.renderer?.updateDisplayRefreshRate(maxFPS)
        }
        let scale = nsView.window?.backingScaleFactor ?? screen?.backingScaleFactor ?? 2.0
        let expected = CGSize(
            width: max(1, nsView.bounds.width * scale),
            height: max(1, nsView.bounds.height * scale)
        )
        if nsView.drawableSize != expected {
            nsView.drawableSize = expected
            context.coordinator.renderer?.requestRedraw()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var renderer: MetalVideoRenderer?
    }
}
#elseif os(iOS)
import UIKit

struct MetalStreamView: UIViewRepresentable {
    let filterSettings: MetalFilterSettings
    let onRendererReady: (MetalVideoRenderer) -> Void

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.autoResizeDrawable = true
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.contentScaleFactor = UIScreen.main.nativeScale
        view.isMultipleTouchEnabled = true
        if let renderer = MetalVideoRenderer(mtkView: view) {
            renderer.settings = filterSettings
            context.coordinator.renderer = renderer
            DispatchQueue.main.async {
                onRendererReady(renderer)
            }
        }
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.renderer?.settings = filterSettings
        let screen = uiView.window?.screen ?? UIScreen.main
        if screen.maximumFramesPerSecond > 0 {
            context.coordinator.renderer?.updateDisplayRefreshRate(screen.maximumFramesPerSecond)
        }
        let scale = screen.nativeScale
        let expected = CGSize(
            width: max(1, uiView.bounds.width * scale),
            height: max(1, uiView.bounds.height * scale)
        )
        if uiView.drawableSize != expected {
            uiView.drawableSize = expected
            context.coordinator.renderer?.requestRedraw()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var renderer: MetalVideoRenderer?
    }
}
#endif
