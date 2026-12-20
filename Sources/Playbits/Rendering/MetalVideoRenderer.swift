import CoreVideo
import Foundation
import Metal
import MetalFX
import MetalKit
import QuartzCore
#if os(iOS)
import UIKit
#endif

public enum UpscalerMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    case off = "Off"
    case metalFX = "MetalFX"
    case fsr1 = "FSR 1.0"
    case neural = "Neural"

    public var id: String { rawValue }

    public static var availableModes: [UpscalerMode] {
        if FrameInterpolatorSupport.isNeuralSRSupported {
            return [.off, .metalFX, .fsr1, .neural]
        }
        return [.off, .metalFX, .fsr1]
    }
}

public enum UpscaleResolutionCap: Int, CaseIterable, Identifiable, Equatable, Sendable {
    case p1440 = 1440
    case p2160 = 2160
    case native = 0

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .p1440: return "1440p"
        case .p2160: return "4K"
        case .native: return "Native"
        }
    }
}

public struct MetalFilterSettings: Equatable, Sendable {
    public var upscaler: UpscalerMode = .metalFX
    public var upscaleCap: UpscaleResolutionCap = .p2160
    public var frameGen: Bool = false
    public var frameGenEngine: FrameGenEngine = .lowLatency
    public var frameGenTargetFPS: Int = 120
    public var smartDedupe: Bool = true       // Skip duplicate frames in 30fps-in-60fps console streams
    public var target30fps4x: Bool = false    // false = 30->60 (2x), true = 30->120 (4x on ProMotion)
    public var fillScreen: Bool = false
    public var sharpening: Float = 0.40       // 0.0 ... 1.0 (5-tap AMD FidelityFX RCAS)
    public var deband: Bool = true
    public var debandStrength: Float = 0.30   // 0.0 ... 1.0
    public var debandThreshold: Float = 0.025 // 0.005 ... 0.08
    public var chromaSiting: Bool = true      // 4:2:0 left-aligned chroma siting fix
    public var vibrance: Float = 0.10         // -0.5 ... 1.0
    public var contrast: Float = 1.02         // 0.5 ... 1.5
    public var brightness: Float = 0.0        // -0.25 ... 0.25

    public var useMetalFX: Bool {
        get { upscaler != .off }
        set { upscaler = newValue ? .metalFX : .off }
    }

    public init() {}
}

public struct RendererTelemetry: Equatable, Sendable {
    public var presentedFps: Double = 0
    public var interpolatedFps: Double = 0
    public var fgProcessMs: Double = 0
    public var fgDroppedCount: Int = 0
    public var fgDuplicateSkipCount: Int = 0
    public var fgUniqueSourceFps: Double = 0
    public var fgEngineLabel: String = "Off"
    public var fgLastError: String? = nil
    public var activeUpscalerLabel: String = "MetalFX"
    public var outputWidth: Int = 0
    public var outputHeight: Int = 0
    public var displayMaxFPS: Int = 120
    public var thermalLabel: String = "Cool"
    public var isThermallyElevated: Bool = false
}

private struct ConvertParams {
    var isFullRange: Int32
    var colorMatrix: Int32
    var chromaSiting: Int32
    var frameIndex: UInt32
    var debandStrength: Float
    var debandThreshold: Float
    var pad: SIMD2<Float> = .zero
}

private struct EasuParams {
    var srcSize: SIMD2<Float>
    var dstSize: SIMD2<Float>
}

private struct PostParams {
    var srcSize: SIMD2<Float>
    var dstSize: SIMD2<Float>
    var viewportOrigin: SIMD2<Float>
    var viewportSize: SIMD2<Float>
    var sharpening: Float
    var vibrance: Float
    var contrast: Float
    var brightness: Float
    var frameIndex: UInt32
    var isExact1To1: UInt32
    var pad: SIMD2<UInt32> = .zero
}

/// Zero-copy VideoToolbox CVPixelBuffer -> Optional Neural SR (or fused ML FG+SR)
/// -> 10-bit RGB10A2 (32-bit/px) -> MetalFX Spatial Scaler / FP16 AMD FSR 1.0 EASU
/// -> Function-Constant-Specialized FP16 5-Tap RCAS / Color -> Smart 60/120Hz Display-Link Present.
final class MetalVideoRenderer: NSObject, MTKViewDelegate {
    private static let intermediateFormat: MTLPixelFormat = .rgb10a2Unorm

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?

    // Function-constant-specialized render pipelines (compiled without unused branches/registers)
    private var nv12Pipelines: [Bool: MTLRenderPipelineState] = [:]
    private var bgraPipelines: [Bool: MTLRenderPipelineState] = [:]
    private var postPipelines: [Int: MTLRenderPipelineState] = [:]
    private var fsrEasuPipeline: MTLComputePipelineState?

    private var rgbaSourceTex: MTLTexture?
    private var upscaledTex: MTLTexture?
    private var spatialScaler: MTLFXSpatialScaler?

    private var srcWidth = 0
    private var srcHeight = 0
    private var scaledWidth = 0
    private var scaledHeight = 0
    private var displayMaxFPS = 120
    private var isBackgrounded = false

    private let frameLock = NSLock()
    private var frameQueue: [PacedFrame] = []
    private var lastDrawnFrame: PacedFrame?
    private var needsRedraw = false
    private var frameCounter: UInt32 = 0

    // Telemetry accumulators (published every ~0.5s)
    private var presentedCount = 0
    private var interpolatedCount = 0
    private var lastTelemetrySample = CACurrentMediaTime()
    private var lastUpscalerLabel = "MetalFX"
    private var lastOutW = 0
    private var lastOutH = 0

    private weak var mtkView: MTKView?
    private var frameInterpolator: AnyObject?
    private var neuralSuperResolver: AnyObject?
    #if os(iOS)
    private var lifecycleObservers: [NSObjectProtocol] = []
    #endif

    var onTelemetryUpdate: ((RendererTelemetry) -> Void)?

    var settings = MetalFilterSettings() {
        didSet {
            guard oldValue != settings else { return }

            #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
            if #available(macOS 15.4, iOS 26.0, *) {
                if oldValue.frameGen && !settings.frameGen {
                    (frameInterpolator as? FrameInterpolator)?.reset()
                    frameLock.lock()
                    frameQueue.removeAll()
                    frameLock.unlock()
                }
                if oldValue.frameGenEngine != settings.frameGenEngine {
                    (frameInterpolator as? FrameInterpolator)?.preferredEngine = settings.frameGenEngine
                }
                let wantFused2x = settings.upscaler == .neural
                if (oldValue.upscaler == .neural) != wantFused2x {
                    (frameInterpolator as? FrameInterpolator)?.spatialScale2x = wantFused2x
                }
                if oldValue.smartDedupe != settings.smartDedupe {
                    (frameInterpolator as? FrameInterpolator)?.smartDedupe = settings.smartDedupe
                }
                if oldValue.target30fps4x != settings.target30fps4x {
                    (frameInterpolator as? FrameInterpolator)?.target30fps4x = settings.target30fps4x
                }
            }
            if #available(macOS 26.0, iOS 26.0, *) {
                let needStandaloneNeural = settings.upscaler == .neural &&
                    !(settings.frameGen && settings.frameGenEngine == .lowLatency && FrameInterpolatorSupport.isLowLatencySupported)
                if !needStandaloneNeural {
                    (neuralSuperResolver as? NeuralSuperResolver)?.reset()
                }
            }
            #endif

            if oldValue.upscaler == .metalFX && settings.upscaler != .metalFX {
                spatialScaler = nil
            }
            if settings.upscaler == .off {
                upscaledTex = nil
                scaledWidth = 0
                scaledHeight = 0
            }

            if oldValue.frameGenTargetFPS != settings.frameGenTargetFPS || oldValue.frameGen != settings.frameGen {
                syncPreferredFrameRate()
            }

            frameLock.lock()
            needsRedraw = true
            frameLock.unlock()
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
        mtkView.isPaused = false
        mtkView.enableSetNeedsDisplay = false
        mtkView.preferredFramesPerSecond = 60
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 3
            #if os(macOS)
            metalLayer.displaySyncEnabled = true
            #endif
        }
        mtkView.delegate = self

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        buildPipelines()
        installLifecycleObservers()
    }

    deinit {
        #if os(iOS)
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        #endif
    }

    private func installLifecycleObservers() {
        #if os(iOS)
        let nc = NotificationCenter.default
        let resign = nc.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isBackgrounded = true
            self.mtkView?.isPaused = true
            self.frameLock.lock()
            self.frameQueue.removeAll()
            self.frameLock.unlock()
            #if !targetEnvironment(simulator) && compiler(>=6.2)
            if #available(iOS 26.0, *) {
                (self.frameInterpolator as? FrameInterpolator)?.reset()
            }
            #endif
        }
        let active = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isBackgrounded = false
            self.mtkView?.isPaused = false
            self.requestRedraw()
        }
        lifecycleObservers = [resign, active]
        #endif
    }

    func updateDisplayRefreshRate(_ maxFPS: Int) {
        let clamped = max(60, maxFPS)
        guard clamped != displayMaxFPS else { return }
        displayMaxFPS = clamped
        syncPreferredFrameRate()
    }

    private func syncPreferredFrameRate() {
        let effectiveCap = min(max(60, settings.frameGenTargetFPS), displayMaxFPS)
        let target = settings.frameGen ? effectiveCap : min(60, displayMaxFPS)

        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if #available(macOS 15.4, iOS 26.0, *) {
            (frameInterpolator as? FrameInterpolator)?.displayMaxFPS = effectiveCap
        }
        #endif

        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.preferredFramesPerSecond = target
        }
    }

    func enqueue(pixelBuffer: CVPixelBuffer) {
        guard !isBackgrounded else { return }

        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if settings.frameGen, #available(macOS 15.4, iOS 26.0, *), FrameInterpolatorSupport.isSupported {
            let interp: FrameInterpolator
            if let existing = frameInterpolator as? FrameInterpolator {
                interp = existing
            } else {
                let created = FrameInterpolator(
                    engine: settings.frameGenEngine,
                    spatialScale2x: settings.upscaler == .neural,
                    smartDedupe: settings.smartDedupe,
                    target30fps4x: settings.target30fps4x
                ) { [weak self] pacedFrame in
                    self?.enqueuePacedFrame(pacedFrame)
                }
                created.displayMaxFPS = min(max(60, settings.frameGenTargetFPS), displayMaxFPS)
                frameInterpolator = created
                interp = created
            }
            interp.enqueue(pixelBuffer)
            return
        }
        #endif

        frameLock.lock()
        frameQueue.removeAll(keepingCapacity: true)
        frameQueue.append(PacedFrame(pixelBuffer: pixelBuffer, presentTime: 0, isInterpolated: false, isAlreadyUpscaled: false))
        frameLock.unlock()
    }

    private func enqueuePacedFrame(_ frame: PacedFrame) {
        frameLock.lock()
        // Allow up to 6 frames so 4x (3 interpolated + 1 real) fits comfortably without eviction
        if frameQueue.count >= 6 {
            frameQueue.removeFirst(frameQueue.count - 5)
        }
        frameQueue.append(frame)
        frameLock.unlock()
    }

    func requestRedraw() {
        frameLock.lock()
        needsRedraw = true
        frameLock.unlock()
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
            let vertexFn = library.makeFunction(name: "fullscreenVertex")
        else {
            print("[MetalVideoRenderer] Failed to load Metal shader library")
            return
        }

        let makeSpecializedPipeline: (String, MTLFunctionConstantValues, MTLPixelFormat) -> MTLRenderPipelineState? = { name, constants, format in
            guard let frag = try? library.makeFunction(name: name, constantValues: constants) else { return nil }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = frag
            desc.colorAttachments[0].pixelFormat = format
            return try? self.device.makeRenderPipelineState(descriptor: desc)
        }

        // Compile 2 specialized variants of Pass 1 (deband off vs on)
        for enableDeband in [false, true] {
            let c = MTLFunctionConstantValues()
            var d = enableDeband
            c.setConstantValue(&d, type: .bool, index: 0)
            if let p = makeSpecializedPipeline("nv12ToRGBAFragment", c, Self.intermediateFormat) {
                nv12Pipelines[enableDeband] = p
            }
            if let p = makeSpecializedPipeline("bgraToRGBAFragment", c, Self.intermediateFormat) {
                bgraPipelines[enableDeband] = p
            }
        }

        // Compile 4 specialized variants of Pass 3 (RCAS off/on x ColorGrade off/on)
        for enableRCAS in [false, true] {
            for enableColor in [false, true] {
                let c = MTLFunctionConstantValues()
                var r = enableRCAS
                var g = enableColor
                c.setConstantValue(&r, type: .bool, index: 1)
                c.setConstantValue(&g, type: .bool, index: 2)
                let key = (enableRCAS ? 1 : 0) | (enableColor ? 2 : 0)
                if let p = makeSpecializedPipeline("postProcessFragment", c, .bgra8Unorm) {
                    postPipelines[key] = p
                }
            }
        }

        if let easuFn = library.makeFunction(name: "fsrEasuCompute") {
            fsrEasuPipeline = try? device.makeComputePipelineState(function: easuFn)
        }
    }

    private func computeViewport(srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> (originX: Int, originY: Int, width: Int, height: Int) {
        let srcAspect = Double(srcW) / Double(srcH)
        let dstAspect = Double(dstW) / Double(dstH)
        let fitByHeight = settings.fillScreen ? (dstAspect < srcAspect) : (dstAspect > srcAspect)

        let vpW: Int
        let vpH: Int
        if fitByHeight {
            vpH = dstH
            vpW = max(1, Int(round(Double(dstH) * srcAspect)))
        } else {
            vpW = dstW
            vpH = max(1, Int(round(Double(dstW) / srcAspect)))
        }
        let originX = (dstW - vpW) / 2
        let originY = (dstH - vpH) / 2
        return (originX, originY, vpW, vpH)
    }

    /// Applies optional resolution cap (e.g. 1440p or 4K max) to prevent excessive GPU load on 5K displays.
    private func computeUpscaleTarget(srcW: Int, srcH: Int, vpW: Int, vpH: Int) -> (width: Int, height: Int) {
        var targetW = max(srcW, vpW)
        var targetH = max(srcH, vpH)

        let maxH = settings.upscaleCap.rawValue
        if maxH > 0 && targetH > maxH {
            let scale = Double(maxH) / Double(targetH)
            targetH = max(srcH, maxH)
            targetW = max(srcW, Int(round(Double(targetW) * scale)))
        }
        return (targetW, targetH)
    }

    private func ensureTexturesAndScaler(srcW: Int, srcH: Int, targetW: Int, targetH: Int, needMetalFX: Bool) {
        guard srcW > 0, srcH > 0, targetW > 0, targetH > 0 else { return }

        let srcChanged = srcW != srcWidth || srcH != srcHeight || rgbaSourceTex == nil
        let dstChanged = targetW != scaledWidth || targetH != scaledHeight || upscaledTex == nil

        // Build MetalFX scaler first so we can query exact optimal texture usage flags
        if needMetalFX && (srcChanged || dstChanged || spatialScaler == nil) {
            if MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                let fxDesc = MTLFXSpatialScalerDescriptor()
                fxDesc.inputWidth = srcW
                fxDesc.inputHeight = srcH
                fxDesc.outputWidth = targetW
                fxDesc.outputHeight = targetH
                fxDesc.colorTextureFormat = Self.intermediateFormat
                fxDesc.outputTextureFormat = Self.intermediateFormat
                fxDesc.colorProcessingMode = .perceptual
                spatialScaler = fxDesc.makeSpatialScaler(device: device)
            } else {
                spatialScaler = nil
            }
        }

        if srcChanged {
            srcWidth = srcW
            srcHeight = srcH

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: Self.intermediateFormat,
                width: srcW,
                height: srcH,
                mipmapped: false
            )
            var usage: MTLTextureUsage = [.renderTarget, .shaderRead]
            if let scaler = spatialScaler {
                usage.formUnion(scaler.colorTextureUsage)
            }
            desc.usage = usage
            desc.storageMode = .private
            rgbaSourceTex = device.makeTexture(descriptor: desc)
        }

        if dstChanged {
            scaledWidth = targetW
            scaledHeight = targetH

            let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: Self.intermediateFormat,
                width: targetW,
                height: targetH,
                mipmapped: false
            )
            // Omit .renderTarget on upscaledTex so Apple Silicon keeps lossless compression enabled
            var usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
            if let scaler = spatialScaler {
                usage.formUnion(scaler.outputTextureUsage)
            }
            outDesc.usage = usage
            outDesc.storageMode = .private
            upscaledTex = device.makeTexture(descriptor: outDesc)
        }
    }

    private func detectColorMatrix(_ pixelBuffer: CVPixelBuffer) -> Int32 {
        guard let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) else {
            return 0
        }
        let matrix = attachment as! CFString
        if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
            return 1
        }
        if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
            return 2
        }
        return 0
    }

    private func currentThermalInfo() -> (label: String, elevated: Bool) {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:  return ("Cool", false)
        case .fair:     return ("Warm", false)
        case .serious:  return ("Hot", true)
        case .critical: return ("Throttling", true)
        @unknown default: return ("Cool", false)
        }
    }

    private func publishTelemetryIfNeeded(now: CFTimeInterval) {
        let elapsed = now - lastTelemetrySample
        guard elapsed >= 0.5 else { return }

        let presFps = Double(presentedCount) / elapsed
        let interpFps = Double(interpolatedCount) / elapsed
        presentedCount = 0
        interpolatedCount = 0
        lastTelemetrySample = now

        var fgMetrics = FrameGenMetrics()
        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if settings.frameGen, #available(macOS 15.4, iOS 26.0, *),
           let interp = frameInterpolator as? FrameInterpolator {
            fgMetrics = interp.metrics
        }
        #endif

        let thermal = currentThermalInfo()
        let telemetry = RendererTelemetry(
            presentedFps: presFps,
            interpolatedFps: interpFps,
            fgProcessMs: fgMetrics.processMs,
            fgDroppedCount: fgMetrics.droppedCount,
            fgDuplicateSkipCount: fgMetrics.duplicateSkipCount,
            fgUniqueSourceFps: fgMetrics.uniqueSourceFps,
            fgEngineLabel: settings.frameGen ? fgMetrics.activeEngine : "Off",
            fgLastError: settings.frameGen ? fgMetrics.lastError : nil,
            activeUpscalerLabel: lastUpscalerLabel,
            outputWidth: lastOutW,
            outputHeight: lastOutH,
            displayMaxFPS: displayMaxFPS,
            thermalLabel: thermal.label,
            isThermallyElevated: thermal.elevated
        )

        if let cb = onTelemetryUpdate {
            DispatchQueue.main.async {
                cb(telemetry)
            }
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        requestRedraw()
    }

    func draw(in view: MTKView) {
        guard !isBackgrounded else { return }
        let now = CACurrentMediaTime()

        var selectedFrame: PacedFrame?
        var isNewFrame = false

        frameLock.lock()
        if !frameQueue.isEmpty {
            let leadWindow: CFTimeInterval = 0.0025
            if frameQueue[0].presentTime <= now + leadWindow {
                var picked = frameQueue.removeFirst()
                while let next = frameQueue.first, next.presentTime <= now {
                    picked = frameQueue.removeFirst()
                }
                selectedFrame = picked
                lastDrawnFrame = picked
                isNewFrame = true
                needsRedraw = false
            }
        }

        if selectedFrame == nil && needsRedraw, let cached = lastDrawnFrame {
            selectedFrame = cached
            needsRedraw = false
        }
        frameLock.unlock()

        publishTelemetryIfNeeded(now: now)

        let debandActive = settings.deband && settings.debandStrength > 0.001
        let rcasActive = settings.sharpening > 0.001
        let colorActive = abs(settings.vibrance) > 0.001 ||
                          abs(settings.contrast - 1.0) > 0.001 ||
                          abs(settings.brightness) > 0.001
        let postKey = (rcasActive ? 1 : 0) | (colorActive ? 2 : 0)

        guard
            let picked = selectedFrame,
            let cache = textureCache,
            let drawable = view.currentDrawable,
            let viewPassDesc = view.currentRenderPassDescriptor,
            let cmdBuf = commandQueue.makeCommandBuffer(),
            let nv12Pipeline = nv12Pipelines[debandActive],
            let bgraPipeline = bgraPipelines[debandActive],
            let postPipeline = postPipelines[postKey]
        else { return }

        if isNewFrame {
            presentedCount += 1
            if picked.isInterpolated {
                interpolatedCount += 1
            }
            frameCounter &+= 1
            if frameCounter % 120 == 0 {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }

        let dstW = drawable.texture.width
        let dstH = drawable.texture.height
        guard dstW > 0, dstH > 0 else { return }

        // Optional Pass 0: Standalone Neural Super-Resolution (skipped if fused ML FG+SR already upscaled)
        var workingBuffer = picked.pixelBuffer
        var didNeuralSR = picked.isAlreadyUpscaled
        var upscalerLabel = picked.isAlreadyUpscaled ? "Neural 2.0× (Fused)" : settings.upscaler.rawValue

        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if !picked.isAlreadyUpscaled,
           settings.upscaler == .neural,
           #available(macOS 26.0, iOS 26.0, *),
           FrameInterpolatorSupport.isNeuralSRSupported {
            let resolver: NeuralSuperResolver
            if let existing = neuralSuperResolver as? NeuralSuperResolver {
                resolver = existing
            } else {
                let created = NeuralSuperResolver()
                neuralSuperResolver = created
                resolver = created
            }
            if let neuralBuf = resolver.encodeIfReady(sourceBuffer: picked.pixelBuffer, commandBuffer: cmdBuf) {
                workingBuffer = neuralBuf
                didNeuralSR = true
                upscalerLabel = resolver.statusLabel
            } else {
                upscalerLabel = resolver.statusLabel
            }
        }
        #endif

        let srcW = CVPixelBufferGetWidth(workingBuffer)
        let srcH = CVPixelBufferGetHeight(workingBuffer)
        guard srcW > 0, srcH > 0 else { return }

        let vp = computeViewport(srcW: srcW, srcH: srcH, dstW: dstW, dstH: dstH)
        let target = computeUpscaleTarget(srcW: srcW, srcH: srcH, vpW: vp.width, vpH: vp.height)
        let needsUpscale = target.width > srcW || target.height > srcH

        let effectiveSpatialMode: UpscalerMode
        if didNeuralSR {
            effectiveSpatialMode = needsUpscale ? .metalFX : .off
        } else if settings.upscaler == .neural {
            effectiveSpatialMode = .metalFX
        } else {
            effectiveSpatialMode = settings.upscaler
        }

        ensureTexturesAndScaler(
            srcW: srcW,
            srcH: srcH,
            targetW: target.width,
            targetH: target.height,
            needMetalFX: effectiveSpatialMode == .metalFX && needsUpscale
        )
        guard let rgbaSourceTex else { return }

        // Pass 1: Zero-copy CVPixelBuffer (NV12 / P010 / BGRA) -> RGB10A2 + optional source-res temporal deband
        let pixelFormat = CVPixelBufferGetPixelFormatType(workingBuffer)
        let isNV12_8 = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                       pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let isP010_10 = pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                        pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isFullRange = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                          pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        let pass1Desc = MTLRenderPassDescriptor()
        pass1Desc.colorAttachments[0].texture = rgbaSourceTex
        pass1Desc.colorAttachments[0].loadAction = .dontCare
        pass1Desc.colorAttachments[0].storeAction = .store

        if isNV12_8 || isP010_10 {
            var yCVTex: CVMetalTexture?
            var cbcrCVTex: CVMetalTexture?
            let yW = CVPixelBufferGetWidthOfPlane(workingBuffer, 0)
            let yH = CVPixelBufferGetHeightOfPlane(workingBuffer, 0)
            let cW = CVPixelBufferGetWidthOfPlane(workingBuffer, 1)
            let cH = CVPixelBufferGetHeightOfPlane(workingBuffer, 1)

            let yFmt: MTLPixelFormat = isP010_10 ? .r16Unorm : .r8Unorm
            let cFmt: MTLPixelFormat = isP010_10 ? .rg16Unorm : .rg8Unorm

            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, workingBuffer, nil, yFmt, yW, yH, 0, &yCVTex)
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, workingBuffer, nil, cFmt, cW, cH, 1, &cbcrCVTex)

            guard
                let yTex = yCVTex.flatMap({ CVMetalTextureGetTexture($0) }),
                let cbcrTex = cbcrCVTex.flatMap({ CVMetalTextureGetTexture($0) }),
                let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass1Desc)
            else { return }

            var params = ConvertParams(
                isFullRange: isFullRange ? 1 : 0,
                colorMatrix: detectColorMatrix(workingBuffer),
                chromaSiting: settings.chromaSiting ? 1 : 0,
                frameIndex: frameCounter,
                debandStrength: debandActive ? settings.debandStrength : 0.0,
                debandThreshold: settings.debandThreshold
            )
            enc.setRenderPipelineState(nv12Pipeline)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(cbcrTex, index: 1)
            enc.setFragmentBytes(&params, length: MemoryLayout<ConvertParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        } else {
            var bgraCVTex: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, workingBuffer, nil, .bgra8Unorm, srcW, srcH, 0, &bgraCVTex)
            guard
                let bgraTex = bgraCVTex.flatMap({ CVMetalTextureGetTexture($0) }),
                let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass1Desc)
            else { return }

            var params = ConvertParams(
                isFullRange: 1,
                colorMatrix: 0,
                chromaSiting: 0,
                frameIndex: frameCounter,
                debandStrength: debandActive ? settings.debandStrength : 0.0,
                debandThreshold: settings.debandThreshold
            )
            enc.setRenderPipelineState(bgraPipeline)
            enc.setFragmentTexture(bgraTex, index: 0)
            enc.setFragmentBytes(&params, length: MemoryLayout<ConvertParams>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        // Pass 2: Spatial Upscaling (Apple MetalFX Spatial or FP16 FSR 1.0 EASU) into RGB10A2
        var presentSourceTex: MTLTexture = rgbaSourceTex
        if needsUpscale, let upscaledTex {
            switch effectiveSpatialMode {
            case .metalFX:
                if let scaler = spatialScaler {
                    scaler.inputContentWidth = srcW
                    scaler.inputContentHeight = srcH
                    scaler.colorTexture = rgbaSourceTex
                    scaler.outputTexture = upscaledTex
                    scaler.encode(commandBuffer: cmdBuf)
                    presentSourceTex = upscaledTex
                    if !didNeuralSR { upscalerLabel = "MetalFX" }
                }
            case .fsr1:
                if let fsrEasuPipeline, let comp = cmdBuf.makeComputeCommandEncoder() {
                    var easu = EasuParams(
                        srcSize: SIMD2<Float>(Float(srcW), Float(srcH)),
                        dstSize: SIMD2<Float>(Float(target.width), Float(target.height))
                    )
                    comp.setComputePipelineState(fsrEasuPipeline)
                    comp.setTexture(rgbaSourceTex, index: 0)
                    comp.setTexture(upscaledTex, index: 1)
                    comp.setBytes(&easu, length: MemoryLayout<EasuParams>.stride, index: 0)
                    let tgSize = MTLSize(width: 16, height: 16, depth: 1)
                    let gridSize = MTLSize(
                        width: (target.width + tgSize.width - 1) / tgSize.width,
                        height: (target.height + tgSize.height - 1) / tgSize.height,
                        depth: 1
                    )
                    comp.dispatchThreadgroups(gridSize, threadsPerThreadgroup: tgSize)
                    comp.endEncoding()
                    presentSourceTex = upscaledTex
                    if !didNeuralSR { upscalerLabel = "FSR 1.0" }
                }
            case .off, .neural:
                if !didNeuralSR { upscalerLabel = "Native" }
            }
        } else if !didNeuralSR {
            upscalerLabel = settings.upscaler == .off ? "Native" : "\(settings.upscaler.rawValue) (1:1)"
        }

        lastUpscalerLabel = upscalerLabel
        lastOutW = presentSourceTex.width
        lastOutH = presentSourceTex.height

        // Pass 3: Specialized Present + optional FP16 5-Tap RCAS + optional Color + Output Dither
        let isExact1To1: UInt32 = (presentSourceTex.width == vp.width && presentSourceTex.height == vp.height) ? 1 : 0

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
                srcSize: SIMD2<Float>(Float(presentSourceTex.width), Float(presentSourceTex.height)),
                dstSize: SIMD2<Float>(Float(dstW), Float(dstH)),
                viewportOrigin: SIMD2<Float>(Float(vp.originX), Float(vp.originY)),
                viewportSize: SIMD2<Float>(Float(vp.width), Float(vp.height)),
                sharpening: settings.sharpening,
                vibrance: settings.vibrance,
                contrast: settings.contrast,
                brightness: settings.brightness,
                frameIndex: frameCounter,
                isExact1To1: isExact1To1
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
