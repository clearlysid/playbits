import CoreVideo
import Foundation
import Metal
import MetalFX
import MetalKit

public struct MetalFilterSettings: Equatable, Sendable {
    public var useMetalFX: Bool = true
    public var frameGen: Bool = false
    public var fillScreen: Bool = false
    public var sharpening: Float = 0.45   // 0.0 ... 1.0 (AMD FidelityFX CAS)
    public var deband: Bool = true
    public var vibrance: Float = 0.12     // -0.5 ... 1.0
    public var contrast: Float = 1.04     // 0.5 ... 1.5
    public var brightness: Float = 0.0    // -0.25 ... 0.25

    public init() {}
}

private struct ConvertParams {
    var isFullRange: Int32
    var deband: Int32
}

private struct PostParams {
    var dstSize: SIMD2<Float>
    var scale: SIMD2<Float>
    var sharpening: Float
    var vibrance: Float
    var contrast: Float
    var brightness: Float
}

/// Zero-copy VideoToolbox CVPixelBuffer -> MetalFX Spatial Scaler -> CAS/Color Metal renderer.
final class MetalVideoRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?

    private var nv12Pipeline: MTLRenderPipelineState?
    private var bgraPipeline: MTLRenderPipelineState?
    private var postPipeline: MTLRenderPipelineState?

    private var rgbaSourceTex: MTLTexture?
    private var upscaledTex: MTLTexture?
    private var spatialScaler: MTLFXSpatialScaler?

    private var srcWidth = 0
    private var srcHeight = 0
    private var scaledWidth = 0
    private var scaledHeight = 0

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private weak var mtkView: MTKView?
    private var frameInterpolator: AnyObject?

    var settings = MetalFilterSettings() {
        didSet {
            #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
            if oldValue.frameGen && !settings.frameGen, #available(macOS 15.4, iOS 26.0, *) {
                (frameInterpolator as? FrameInterpolator)?.reset()
            }
            #endif
        }
    }

    init?(mtkView: MTKView) {
        guard
            let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue()
        else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.mtkView = mtkView
        super.init()

        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.delegate = self

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        buildPipelines()
    }

    func enqueue(pixelBuffer: CVPixelBuffer) {
        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if settings.frameGen, #available(macOS 15.4, iOS 26.0, *), FrameInterpolatorSupport.isSupported {
            let interp: FrameInterpolator
            if let existing = frameInterpolator as? FrameInterpolator {
                interp = existing
            } else {
                let created = FrameInterpolator { [weak self] outputBuffer in
                    self?.present(pixelBuffer: outputBuffer)
                }
                frameInterpolator = created
                interp = created
            }
            interp.enqueue(pixelBuffer)
            return
        }
        #endif
        present(pixelBuffer: pixelBuffer)
    }

    private func present(pixelBuffer: CVPixelBuffer) {
        frameLock.lock()
        latestPixelBuffer = pixelBuffer
        frameLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.draw()
        }
    }

    private func buildPipelines() {
        let library: MTLLibrary? =
            (try? device.makeDefaultLibrary(bundle: .main))
            ?? device.makeDefaultLibrary()
            ?? {
                guard
                    let url = Bundle.main.url(forResource: "MetalVideoShaders", withExtension: "metal"),
                    let source = try? String(contentsOf: url, encoding: .utf8)
                else { return nil }
                return try? device.makeLibrary(source: source, options: nil)
            }()

        guard
            let library,
            let vertexFn = library.makeFunction(name: "fullscreenVertex"),
            let nv12Fn = library.makeFunction(name: "nv12ToRGBAFragment"),
            let bgraFn = library.makeFunction(name: "bgraToRGBAFragment"),
            let postFn = library.makeFunction(name: "postProcessFragment")
        else {
            print("[MetalVideoRenderer] Failed to load Metal shader library")
            return
        }

        let makePipeline: (MTLFunction, MTLPixelFormat) -> MTLRenderPipelineState? = { frag, format in
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = frag
            desc.colorAttachments[0].pixelFormat = format
            return try? self.device.makeRenderPipelineState(descriptor: desc)
        }

        nv12Pipeline = makePipeline(nv12Fn, .rgba8Unorm)
        bgraPipeline = makePipeline(bgraFn, .rgba8Unorm)
        postPipeline = makePipeline(postFn, .bgra8Unorm)
    }

    private func ensureTexturesAndScaler(srcW: Int, srcH: Int, dstW: Int, dstH: Int) {
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0 else { return }

        let srcChanged = srcW != srcWidth || srcH != srcHeight || rgbaSourceTex == nil
        if srcChanged {
            srcWidth = srcW
            srcHeight = srcH

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: srcW,
                height: srcH,
                mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            rgbaSourceTex = device.makeTexture(descriptor: desc)
        }

        // Aspect-matched target dimensions for MetalFX spatial upscaling
        let srcAspect = Float(srcW) / Float(srcH)
        let dstAspect = Float(dstW) / Float(dstH)
        let targetW: Int
        let targetH: Int
        let fitByHeight = settings.fillScreen ? (dstAspect < srcAspect) : (dstAspect > srcAspect)
        if fitByHeight {
            targetH = max(srcH, dstH)
            targetW = max(srcW, Int(round(Float(targetH) * srcAspect)))
        } else {
            targetW = max(srcW, dstW)
            targetH = max(srcH, Int(round(Float(targetW) / srcAspect)))
        }

        let dstChanged = targetW != scaledWidth || targetH != scaledHeight || upscaledTex == nil
        if dstChanged {
            scaledWidth = targetW
            scaledHeight = targetH

            let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: targetW,
                height: targetH,
                mipmapped: false
            )
            outDesc.usage = [.renderTarget, .shaderRead, .shaderWrite]
            outDesc.storageMode = .private
            upscaledTex = device.makeTexture(descriptor: outDesc)
        }

        if srcChanged || dstChanged || spatialScaler == nil {
            if MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                let fxDesc = MTLFXSpatialScalerDescriptor()
                fxDesc.inputWidth = srcW
                fxDesc.inputHeight = srcH
                fxDesc.outputWidth = targetW
                fxDesc.outputHeight = targetH
                fxDesc.colorTextureFormat = .rgba8Unorm
                fxDesc.outputTextureFormat = .rgba8Unorm
                fxDesc.colorProcessingMode = .perceptual
                spatialScaler = fxDesc.makeSpatialScaler(device: device)
            } else {
                spatialScaler = nil
            }
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.draw()
    }

    func draw(in view: MTKView) {
        frameLock.lock()
        let pixelBuffer = latestPixelBuffer
        frameLock.unlock()

        guard
            let pixelBuffer,
            let cache = textureCache,
            let drawable = view.currentDrawable,
            let viewPassDesc = view.currentRenderPassDescriptor,
            let cmdBuf = commandQueue.makeCommandBuffer(),
            let nv12Pipeline,
            let bgraPipeline,
            let postPipeline
        else { return }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        let dstW = drawable.texture.width
        let dstH = drawable.texture.height
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0 else { return }

        ensureTexturesAndScaler(srcW: srcW, srcH: srcH, dstW: dstW, dstH: dstH)
        guard let rgbaSourceTex else { return }

        // Pass 1: Zero-copy CVPixelBuffer (NV12 or BGRA) -> RGBA texture (+ optional debanding)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isNV12 = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                     pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

        let pass1Desc = MTLRenderPassDescriptor()
        pass1Desc.colorAttachments[0].texture = rgbaSourceTex
        pass1Desc.colorAttachments[0].loadAction = .dontCare
        pass1Desc.colorAttachments[0].storeAction = .store

        if isNV12 {
            var yCVTex: CVMetalTexture?
            var cbcrCVTex: CVMetalTexture?
            let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let cW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let cH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, yW, yH, 0, &yCVTex)
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, cW, cH, 1, &cbcrCVTex)

            guard
                let yTex = yCVTex.flatMap({ CVMetalTextureGetTexture($0) }),
                let cbcrTex = cbcrCVTex.flatMap({ CVMetalTextureGetTexture($0) }),
                let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass1Desc)
            else { return }

            var params = ConvertParams(
                isFullRange: pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 1 : 0,
                deband: settings.deband ? 1 : 0
            )
            enc.setRenderPipelineState(nv12Pipeline)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(cbcrTex, index: 1)
            enc.setFragmentBytes(&params, length: MemoryLayout<ConvertParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        } else {
            var bgraCVTex: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, srcW, srcH, 0, &bgraCVTex)
            guard
                let bgraTex = bgraCVTex.flatMap({ CVMetalTextureGetTexture($0) }),
                let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass1Desc)
            else { return }

            var params = ConvertParams(isFullRange: 1, deband: settings.deband ? 1 : 0)
            enc.setRenderPipelineState(bgraPipeline)
            enc.setFragmentTexture(bgraTex, index: 0)
            enc.setFragmentBytes(&params, length: MemoryLayout<ConvertParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        // Pass 2 (Optional): Apple MetalFX Spatial Upscaling to native Retina resolution
        var presentSourceTex: MTLTexture = rgbaSourceTex
        if settings.useMetalFX, let scaler = spatialScaler, let upscaledTex, scaledWidth >= srcW, scaledHeight >= srcH {
            scaler.inputContentWidth = srcW
            scaler.inputContentHeight = srcH
            scaler.colorTexture = rgbaSourceTex
            scaler.outputTexture = upscaledTex
            scaler.encode(commandBuffer: cmdBuf)
            presentSourceTex = upscaledTex
        }

        // Pass 3: Aspect-fitted (or aspect-filled) present + AMD FidelityFX CAS + Vibrance/Contrast/Brightness -> MTKView Drawable
        let srcAspect = Float(srcW) / Float(srcH)
        let dstAspect = Float(dstW) / Float(dstH)
        let scale: SIMD2<Float>
        if settings.fillScreen {
            scale = dstAspect > srcAspect
                ? SIMD2<Float>(1.0, dstAspect / srcAspect)
                : SIMD2<Float>(srcAspect / dstAspect, 1.0)
        } else {
            scale = dstAspect > srcAspect
                ? SIMD2<Float>(srcAspect / dstAspect, 1.0)
                : SIMD2<Float>(1.0, dstAspect / srcAspect)
        }

        if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: viewPassDesc) {
            enc.setViewport(MTLViewport(
                originX: 0,
                originY: 0,
                width: Double(dstW),
                height: Double(dstH),
                znear: 0,
                zfar: 1
            ))
            var post = PostParams(
                dstSize: SIMD2<Float>(Float(dstW), Float(dstH)),
                scale: scale,
                sharpening: settings.sharpening,
                vibrance: settings.vibrance,
                contrast: settings.contrast,
                brightness: settings.brightness
            )
            enc.setRenderPipelineState(postPipeline)
            enc.setFragmentTexture(presentSourceTex, index: 0)
            enc.setFragmentBytes(&post, length: MemoryLayout<PostParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
