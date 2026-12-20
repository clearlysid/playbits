import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

public enum FrameGenEngine: String, CaseIterable, Identifiable, Equatable, Sendable {
    case lowLatency = "Low-Latency"
    case opticalFlow = "Optical Flow"

    public var id: String { rawValue }
}

struct PacedFrame {
    let pixelBuffer: CVPixelBuffer
    let presentTime: CFTimeInterval
    let isInterpolated: Bool
    let isAlreadyUpscaled: Bool
}

struct FrameGenMetrics: Sendable {
    var activeEngine: String = "Off"
    var processMs: Double = 0
    var droppedCount: Int = 0
    var duplicateSkipCount: Int = 0
    var uniqueSourceFps: Double = 0
    var lastError: String? = nil
}

enum FrameInterpolatorSupport {
    static var isLowLatencySupported: Bool {
        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if #available(macOS 26.0, iOS 26.0, *) {
            return VTLowLatencyFrameInterpolationConfiguration.isSupported
        }
        #endif
        return false
    }

    static var isOpticalFlowSupported: Bool {
        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if #available(macOS 15.4, iOS 26.0, *) {
            #if compiler(>=6.2)
            return VTFrameRateConversionConfiguration.isSupported
            #else
            return VTFrameRateConversionConfiguration.processorSupported
            #endif
        }
        #endif
        return false
    }

    static var isSupported: Bool {
        isLowLatencySupported || isOpticalFlowSupported
    }

    static var isNeuralSRSupported: Bool {
        #if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
        if #available(macOS 26.0, iOS 26.0, *) {
            return VTLowLatencySuperResolutionScalerConfiguration.isSupported
        }
        #endif
        return false
    }
}

#if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
/// Hardware-accelerated frame generator backed by VideoToolbox's `VTFrameProcessor`.
/// - Prefers Apple's macOS 26 / iOS 26 `VTLowLatencyFrameInterpolationConfiguration`.
/// - Detects duplicated frames in 30fps-in-60fps console streams via a ~3µs sparse luma MAD check,
///   skipping wasted ML passes and pacing unique frames evenly at 2x (30->60) or 4x (30->120).
/// - Automatically uses fused `spatialScaleFactor: 2` when Neural SR + 2x FrameGen are both active.
@available(macOS 15.4, iOS 26.0, *)
final class FrameInterpolator {
    private enum ActiveBackend: Equatable {
        case none
        case lowLatency1        // 1 intermediate [0.5] (2x)
        case lowLatency3        // 3 intermediates [0.25, 0.5, 0.75] (4x for 30->120)
        case lowLatencyFused2x  // Fused 2x spatial + 1 intermediate [0.5]
        case opticalFlow
    }

    private let queue = DispatchQueue(label: "com.playbits.framegen", qos: .userInteractive)
    private let onOutputFrame: (PacedFrame) -> Void

    private var processor: VTFrameProcessor?
    private var pool: CVPixelBufferPool?
    private var transferSession: VTPixelTransferSession?
    private var conversionPool: CVPixelBufferPool?
    private var configuredWidth = 0
    private var configuredHeight = 0
    private var configuredFormat: OSType = 0
    private var activeBackend: ActiveBackend = .none

    private var requestedEngine: FrameGenEngine = .lowLatency
    private var requestedSpatialScale2x: Bool = false
    private var maxOutputFPS: Int = 120
    private var smartDedupeEnabled: Bool = true
    private var allow4xFor30fps: Bool = false

    private var previousBuffer: CVPixelBuffer?
    private var pendingNextBuffer: CVPixelBuffer?
    private var prevFingerprint: [UInt8] = []
    private var consecutiveDuplicates = 0
    private var previousUniqueArrivalTime: CFTimeInterval = 0
    private var smoothedUniqueInterval: CFTimeInterval = 1.0 / 60.0
    private var lastScheduledPresentTime: CFTimeInterval = 0
    private var frameIndex: Int64 = 0
    private var isProcessing = false
    private var pendingTeardown = false
    private var needsRandomSubmission = true

    private let metricsLock = NSLock()
    private var _metrics = FrameGenMetrics()

    var preferredEngine: FrameGenEngine {
        get { queue.sync { requestedEngine } }
        set {
            queue.async { [weak self] in
                guard let self, self.requestedEngine != newValue else { return }
                self.requestedEngine = newValue
                self.resetLocked()
            }
        }
    }

    var spatialScale2x: Bool {
        get { queue.sync { requestedSpatialScale2x } }
        set {
            queue.async { [weak self] in
                guard let self, self.requestedSpatialScale2x != newValue else { return }
                self.requestedSpatialScale2x = newValue
                self.resetLocked()
            }
        }
    }

    var displayMaxFPS: Int {
        get { queue.sync { maxOutputFPS } }
        set {
            let clamped = max(60, newValue)
            queue.async { [weak self] in
                self?.maxOutputFPS = clamped
            }
        }
    }

    var smartDedupe: Bool {
        get { queue.sync { smartDedupeEnabled } }
        set {
            queue.async { [weak self] in
                guard let self, self.smartDedupeEnabled != newValue else { return }
                self.smartDedupeEnabled = newValue
                self.prevFingerprint.removeAll(keepingCapacity: true)
                self.consecutiveDuplicates = 0
                if !newValue {
                    self.smoothedUniqueInterval = 1.0 / 60.0
                }
            }
        }
    }

    var target30fps4x: Bool {
        get { queue.sync { allow4xFor30fps } }
        set {
            queue.async { [weak self] in
                guard let self, self.allow4xFor30fps != newValue else { return }
                self.allow4xFor30fps = newValue
            }
        }
    }

    var metrics: FrameGenMetrics {
        metricsLock.lock()
        let copy = _metrics
        metricsLock.unlock()
        return copy
    }

    init(
        engine: FrameGenEngine = .lowLatency,
        spatialScale2x: Bool = false,
        smartDedupe: Bool = true,
        target30fps4x: Bool = false,
        onOutputFrame: @escaping (PacedFrame) -> Void
    ) {
        self.requestedEngine = engine
        self.requestedSpatialScale2x = spatialScale2x
        self.smartDedupeEnabled = smartDedupe
        self.allow4xFor30fps = target30fps4x
        self.onOutputFrame = onOutputFrame
    }

    deinit {
        processor?.endSession()
        if let ts = transferSession {
            VTPixelTransferSessionInvalidate(ts)
        }
    }

    func reset() {
        queue.async { [weak self] in
            self?.resetLocked()
        }
    }

    func enqueue(_ buffer: CVPixelBuffer) {
        let arrival = CACurrentMediaTime()
        queue.async { [weak self] in
            self?.handleIncomingFrame(buffer, arrival: arrival)
        }
    }

    private func updateMetrics(_ mutate: (inout FrameGenMetrics) -> Void) {
        metricsLock.lock()
        mutate(&_metrics)
        metricsLock.unlock()
    }

    private func resetLocked() {
        previousBuffer = nil
        pendingNextBuffer = nil
        prevFingerprint.removeAll(keepingCapacity: true)
        consecutiveDuplicates = 0
        previousUniqueArrivalTime = 0
        smoothedUniqueInterval = 1.0 / 60.0
        lastScheduledPresentTime = 0
        needsRandomSubmission = true
        updateMetrics {
            $0.activeEngine = "Off"
            $0.processMs = 0
            $0.uniqueSourceFps = 0
            $0.lastError = nil
        }
        if isProcessing {
            pendingTeardown = true
        } else {
            teardownSessionLocked()
        }
    }

    private func teardownSessionLocked() {
        pendingTeardown = false
        processor?.endSession()
        processor = nil
        pool = nil
        conversionPool = nil
        if let ts = transferSession {
            VTPixelTransferSessionInvalidate(ts)
            transferSession = nil
        }
        configuredWidth = 0
        configuredHeight = 0
        configuredFormat = 0
        activeBackend = .none
    }

    /// Converts incoming CVPixelBuffers whose format isn't accepted by VTFrameProcessor
    /// (e.g. WebRTC 420f / BGRA or 10-bit x420) into hardware 420v via VTPixelTransferSession (~0.2ms).
    private func normalizeToProcessorFormat(_ buffer: CVPixelBuffer, width: Int, height: Int, targetFormat: OSType) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(buffer) == targetFormat {
            return buffer
        }

        if transferSession == nil {
            var ts: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &ts) == noErr,
                  let ts else { return nil }
            transferSession = ts
        }

        if conversionPool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: targetFormat,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 4
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, attrs as CFDictionary, &newPool) == kCVReturnSuccess,
                  let newPool else { return nil }
            conversionPool = newPool
        }

        guard let ts = transferSession, let convPool = conversionPool else { return nil }
        var converted: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, convPool, &converted) == kCVReturnSuccess,
              let converted else { return nil }

        guard VTPixelTransferSessionTransferImage(ts, from: buffer, to: converted) == noErr else {
            return nil
        }
        return converted
    }

    /// Samples a sparse 16x12 (192-point) luma grid across the inner 80% of the frame (~3µs on Apple Silicon).
    private func extractLumaFingerprint(_ buffer: CVPixelBuffer) -> [UInt8]? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 32, height >= 32 else { return nil }

        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let format = CVPixelBufferGetPixelFormatType(buffer)
        let cols = 16
        let rows = 12
        var result = [UInt8](repeating: 0, count: cols * rows)

        let xStart = width / 10
        let xSpan = max(1, (width * 8) / 10)
        let yStart = height / 10
        let ySpan = max(1, (height * 8) / 10)

        let isNV12_8 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                       format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let isP010_10 = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                        format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange

        if isNV12_8 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            var idx = 0
            for r in 0..<rows {
                let y = yStart + (r * ySpan) / rows
                let rowPtr = base.advanced(by: y * stride)
                for c in 0..<cols {
                    let x = xStart + (c * xSpan) / cols
                    result[idx] = rowPtr[x]
                    idx += 1
                }
            }
            return result
        } else if isP010_10 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt16.self) else {
                return nil
            }
            let strideU16 = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
            var idx = 0
            for r in 0..<rows {
                let y = yStart + (r * ySpan) / rows
                let rowPtr = base.advanced(by: y * strideU16)
                for c in 0..<cols {
                    let x = xStart + (c * xSpan) / cols
                    result[idx] = UInt8(rowPtr[x] >> 8)
                    idx += 1
                }
            }
            return result
        } else {
            // BGRA / 32-bit packed: sample green channel as luma proxy
            guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            var idx = 0
            for r in 0..<rows {
                let y = yStart + (r * ySpan) / rows
                let rowPtr = base.advanced(by: y * stride)
                for c in 0..<cols {
                    let x = xStart + (c * xSpan) / cols
                    result[idx] = rowPtr[x * 4 + 1]
                    idx += 1
                }
            }
            return result
        }
    }

    private func isDuplicateFingerprint(_ current: [UInt8], previous: [UInt8]) -> Bool {
        guard current.count == previous.count, !current.isEmpty else { return false }
        var sumDiff = 0
        var changed = 0
        for i in 0..<current.count {
            let d = abs(Int(current[i]) - Int(previous[i]))
            sumDiff += d
            if d > 3 {
                changed += 1
            }
        }
        let mad = Double(sumDiff) / Double(current.count)
        return mad < 0.85 && changed <= 3
    }

    private func ensureSession(width: Int, height: Int, want3Intermediates: Bool) -> Bool {
        let desiredBackend: ActiveBackend
        if requestedEngine == .lowLatency && FrameInterpolatorSupport.isLowLatencySupported {
            if requestedSpatialScale2x {
                desiredBackend = .lowLatencyFused2x
            } else if want3Intermediates {
                desiredBackend = .lowLatency3
            } else {
                desiredBackend = .lowLatency1
            }
        } else if FrameInterpolatorSupport.isOpticalFlowSupported {
            desiredBackend = .opticalFlow
        } else {
            desiredBackend = .none
        }

        if processor != nil,
           pool != nil,
           configuredWidth == width,
           configuredHeight == height,
           activeBackend == desiredBackend {
            return true
        }

        teardownSessionLocked()

        // VTLowLatencyFrameInterpolation requires 420v (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange).
        let lowLatencyFmt = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        if desiredBackend == .lowLatencyFused2x {
            if #available(macOS 26.0, iOS 26.0, *) {
                if let config = VTLowLatencyFrameInterpolationConfiguration(
                    frameWidth: width,
                    frameHeight: height,
                    spatialScaleFactor: 2
                ) {
                    let fmt = config.supportedPixelFormats.first ?? lowLatencyFmt
                    if startProcessor(
                        configuration: config,
                        destAttributes: config.destinationPixelBufferAttributes,
                        srcWidth: width,
                        srcHeight: height,
                        dstWidth: width * 2,
                        dstHeight: height * 2,
                        pixelFormat: fmt,
                        backend: .lowLatencyFused2x,
                        label: "Fused 2× ML"
                    ) {
                        return true
                    }
                }
            }
        }

        if desiredBackend == .lowLatency3 {
            if #available(macOS 26.0, iOS 26.0, *) {
                if let config = VTLowLatencyFrameInterpolationConfiguration(
                    frameWidth: width,
                    frameHeight: height,
                    numberOfInterpolatedFrames: 2
                ) {
                    let fmt = config.supportedPixelFormats.first ?? lowLatencyFmt
                    if startProcessor(
                        configuration: config,
                        destAttributes: config.destinationPixelBufferAttributes,
                        srcWidth: width,
                        srcHeight: height,
                        dstWidth: width,
                        dstHeight: height,
                        pixelFormat: fmt,
                        backend: .lowLatency3,
                        label: "Low-Latency 4×"
                    ) {
                        return true
                    }
                }
            }
        }

        if desiredBackend == .lowLatency1 || desiredBackend == .lowLatency3 || desiredBackend == .lowLatencyFused2x {
            if #available(macOS 26.0, iOS 26.0, *) {
                if let config = VTLowLatencyFrameInterpolationConfiguration(
                    frameWidth: width,
                    frameHeight: height,
                    numberOfInterpolatedFrames: 1
                ) {
                    let fmt = config.supportedPixelFormats.first ?? lowLatencyFmt
                    if startProcessor(
                        configuration: config,
                        destAttributes: config.destinationPixelBufferAttributes,
                        srcWidth: width,
                        srcHeight: height,
                        dstWidth: width,
                        dstHeight: height,
                        pixelFormat: fmt,
                        backend: .lowLatency1,
                        label: "Low-Latency ML"
                    ) {
                        return true
                    }
                }
            }
        }

        if let config = VTFrameRateConversionConfiguration(
            frameWidth: width,
            frameHeight: height,
            usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: .revision1
        ) {
            if startProcessor(
                configuration: config,
                destAttributes: config.destinationPixelBufferAttributes,
                srcWidth: width,
                srcHeight: height,
                dstWidth: width,
                dstHeight: height,
                pixelFormat: lowLatencyFmt,
                backend: .opticalFlow,
                label: want3Intermediates ? "Optical Flow 4×" : "Optical Flow"
            ) {
                return true
            }
        }

        return false
    }

    private func startProcessor(
        configuration: any VTFrameProcessorConfiguration,
        destAttributes: [String: Any],
        srcWidth: Int,
        srcHeight: Int,
        dstWidth: Int,
        dstHeight: Int,
        pixelFormat: OSType,
        backend: ActiveBackend,
        label: String
    ) -> Bool {
        let proc = VTFrameProcessor()
        do {
            try proc.startSession(configuration: configuration)
        } catch {
            print("[FrameInterpolator] Failed to start \(label) session: \(error)")
            updateMetrics { $0.lastError = error.localizedDescription }
            return false
        }

        let desiredAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: dstWidth,
            kCVPixelBufferHeightKey as String: dstHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var resolvedDict: CFDictionary?
        let status = CVPixelBufferCreateResolvedAttributesDictionary(
            kCFAllocatorDefault,
            [destAttributes as CFDictionary, desiredAttrs as CFDictionary] as CFArray,
            &resolvedDict
        )

        var newPool: CVPixelBufferPool?
        let minBuffers = (backend == .lowLatency3 || backend == .lowLatencyFused2x) ? 10 : 6
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: minBuffers
        ]
        let poolStatus = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttrs as CFDictionary,
            (status == kCVReturnSuccess ? resolvedDict : desiredAttrs as CFDictionary),
            &newPool
        )
        guard poolStatus == kCVReturnSuccess, let newPool else {
            proc.endSession()
            updateMetrics { $0.lastError = "Pool alloc failed (\(poolStatus))" }
            return false
        }

        self.processor = proc
        self.pool = newPool
        self.configuredWidth = srcWidth
        self.configuredHeight = srcHeight
        self.configuredFormat = pixelFormat
        self.activeBackend = backend
        self.needsRandomSubmission = true
        updateMetrics {
            $0.activeEngine = label
            $0.lastError = nil
        }
        return true
    }

    private func handleIncomingFrame(_ current: CVPixelBuffer, arrival: CFTimeInterval) {
        let width = CVPixelBufferGetWidth(current)
        let height = CVPixelBufferGetHeight(current)
        let format = CVPixelBufferGetPixelFormatType(current)
        guard width > 0, height > 0 else { return }

        // 1. Smart Duplicate-Frame Detection for 30fps-in-60fps console streams
        if smartDedupeEnabled, let fp = extractLumaFingerprint(current) {
            if !prevFingerprint.isEmpty && isDuplicateFingerprint(fp, previous: prevFingerprint) {
                consecutiveDuplicates += 1
                updateMetrics { $0.duplicateSkipCount += 1 }

                // For 1-2 consecutive dupes (standard 30fps-in-60fps cadence), skip completely:
                // saves 50% of ML/ANE power and eliminates 3:1 stutter!
                if consecutiveDuplicates <= 2 {
                    return
                }

                // For static screens / pause menus (>2 consecutive dupes), pass through every other
                // frame with zero ML cost so subtle UI animations (e.g. cursors) stay responsive.
                if consecutiveDuplicates % 2 == 0 {
                    let now = CACurrentMediaTime()
                    lastScheduledPresentTime = now
                    needsRandomSubmission = true
                    onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
                }
                return
            }
            prevFingerprint = fp
            consecutiveDuplicates = 0
        }

        // 2. Update true unique-frame interval (e.g. 33.3ms for 30fps game, 16.67ms for 60fps game)
        if previousUniqueArrivalTime > 0 {
            let dt = arrival - previousUniqueArrivalTime
            if dt >= (1.0 / 130.0) && dt <= (1.0 / 12.0) {
                smoothedUniqueInterval = smoothedUniqueInterval * 0.8 + dt * 0.2
            }
        }
        previousUniqueArrivalTime = arrival

        let uniqueFPS = 1.0 / max(smoothedUniqueInterval, 1.0 / 130.0)
        updateMetrics { $0.uniqueSourceFps = uniqueFPS }

        // 3. Skip ML interpolation when unique game FPS already saturates display max refresh
        // (e.g. 60fps game on a 60Hz iPad/monitor), while still allowing 30fps -> 60fps!
        if !requestedSpatialScale2x && uniqueFPS >= Double(maxOutputFPS) * 0.85 {
            previousBuffer = current
            needsRandomSubmission = true
            let now = CACurrentMediaTime()
            lastScheduledPresentTime = now
            updateMetrics {
                $0.activeEngine = "Bypassed (\(maxOutputFPS)Hz cap)"
                $0.processMs = 0
                $0.lastError = nil
            }
            onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
            return
        }

        if isProcessing {
            if pendingNextBuffer != nil {
                updateMetrics { $0.droppedCount += 1 }
            }
            pendingNextBuffer = current
            return
        }

        processPairIfPossible(current: current)
    }

    private func processPairIfPossible(current: CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(current)
        let height = CVPixelBufferGetHeight(current)

        let uniqueFPS = 1.0 / max(smoothedUniqueInterval, 1.0 / 130.0)
        let is30fpsGame = smartDedupeEnabled && uniqueFPS < 42.0
        let want3Intermediates = is30fpsGame && allow4xFor30fps && maxOutputFPS >= 100 && !requestedSpatialScale2x

        guard ensureSession(width: width, height: height, want3Intermediates: want3Intermediates),
              let processor,
              let pool,
              let normalizedCurrent = normalizeToProcessorFormat(current, width: width, height: height, targetFormat: configuredFormat)
        else {
            previousBuffer = nil
            needsRandomSubmission = true
            let now = CACurrentMediaTime()
            lastScheduledPresentTime = now
            onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
            return
        }

        guard let prev = previousBuffer,
              CVPixelBufferGetWidth(prev) == width,
              CVPixelBufferGetHeight(prev) == height,
              CVPixelBufferGetPixelFormatType(prev) == configuredFormat else {
            previousBuffer = normalizedCurrent
            needsRandomSubmission = true
            let now = CACurrentMediaTime()
            lastScheduledPresentTime = now
            onOutputFrame(PacedFrame(pixelBuffer: normalizedCurrent, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
            return
        }

        let current = normalizedCurrent

        let use3Intermediates = (activeBackend == .lowLatency3) || (activeBackend == .opticalFlow && want3Intermediates)
        let isFused2x = activeBackend == .lowLatencyFused2x
        let phases: [Float] = use3Intermediates ? [0.25, 0.5, 0.75] : [0.5]

        var interpBuffers: [CVPixelBuffer] = []
        interpBuffers.reserveCapacity(phases.count)
        for _ in 0..<phases.count {
            var buf: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buf) == kCVReturnSuccess, let buf else {
                previousBuffer = current
                let now = CACurrentMediaTime()
                lastScheduledPresentTime = now
                onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
                return
            }
            interpBuffers.append(buf)
        }

        var scaledCurrentBuffer: CVPixelBuffer?
        if isFused2x {
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &scaledCurrentBuffer) == kCVReturnSuccess,
                  scaledCurrentBuffer != nil else {
                previousBuffer = current
                let now = CACurrentMediaTime()
                onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
                return
            }
        }

        let timescale: CMTimeScale = 6000
        let prevPTS = CMTime(value: frameIndex * 100, timescale: timescale)
        let currPTS = CMTime(value: (frameIndex + 1) * 100, timescale: timescale)
        var dstFrames: [VTFrameProcessorFrame] = []
        dstFrames.reserveCapacity(phases.count + (isFused2x ? 1 : 0))

        for (i, phase) in phases.enumerated() {
            let pts = CMTime(value: frameIndex * 100 + Int64(round(phase * 100.0)), timescale: timescale)
            guard let f = VTFrameProcessorFrame(buffer: interpBuffers[i], presentationTimeStamp: pts) else {
                previousBuffer = current
                let now = CACurrentMediaTime()
                onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
                return
            }
            dstFrames.append(f)
        }

        frameIndex += 1

        guard
            let prevFrame = VTFrameProcessorFrame(buffer: prev, presentationTimeStamp: prevPTS),
            let currFrame = VTFrameProcessorFrame(buffer: current, presentationTimeStamp: currPTS)
        else {
            previousBuffer = current
            let now = CACurrentMediaTime()
            onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
            return
        }

        let params: (any VTFrameProcessorParameters)?
        switch activeBackend {
        case .lowLatencyFused2x:
            if #available(macOS 26.0, iOS 26.0, *),
               let scaledBuf = scaledCurrentBuffer,
               let dstCurrFrame = VTFrameProcessorFrame(buffer: scaledBuf, presentationTimeStamp: currPTS) {
                dstFrames.append(dstCurrFrame)
                params = VTLowLatencyFrameInterpolationParameters(
                    sourceFrame: currFrame,
                    previousFrame: prevFrame,
                    interpolationPhase: phases,
                    destinationFrames: dstFrames
                )
            } else {
                params = nil
            }
        case .lowLatency1, .lowLatency3:
            if #available(macOS 26.0, iOS 26.0, *) {
                params = VTLowLatencyFrameInterpolationParameters(
                    sourceFrame: currFrame,
                    previousFrame: prevFrame,
                    interpolationPhase: phases,
                    destinationFrames: dstFrames
                )
            } else {
                params = nil
            }
        case .opticalFlow:
            let mode: VTFrameRateConversionParameters.SubmissionMode =
                needsRandomSubmission ? .random : .sequential
            needsRandomSubmission = false
            params = VTFrameRateConversionParameters(
                sourceFrame: prevFrame,
                nextFrame: currFrame,
                opticalFlow: nil,
                interpolationPhase: phases,
                submissionMode: mode,
                destinationFrames: dstFrames
            )
        case .none:
            params = nil
        }

        guard let params else {
            previousBuffer = current
            let now = CACurrentMediaTime()
            onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
            return
        }

        previousBuffer = current
        isProcessing = true
        let submitTime = CACurrentMediaTime()

        processor.process(parameters: params) { _, error in
            let elapsedMs = (CACurrentMediaTime() - submitTime) * 1000.0
            self.queue.async {
                self.isProcessing = false

                if self.pendingTeardown {
                    self.teardownSessionLocked()
                    return
                }

                let now = CACurrentMediaTime()
                let totalOutputs = interpBuffers.count + 1
                let step = self.smoothedUniqueInterval / Double(totalOutputs)

                if let error {
                    let nsErr = error as NSError
                    print("[FrameInterpolator] process error (\(nsErr.code)): \(error.localizedDescription)")
                    self.needsRandomSubmission = true
                    self.updateMetrics {
                        $0.droppedCount += 1
                        $0.lastError = "Error \(nsErr.code): \(nsErr.localizedDescription)"
                    }
                    self.lastScheduledPresentTime = now
                    self.onOutputFrame(PacedFrame(pixelBuffer: current, presentTime: now, isInterpolated: false, isAlreadyUpscaled: false))
                } else {
                    self.updateMetrics {
                        $0.processMs = $0.processMs == 0 ? elapsedMs : ($0.processMs * 0.8 + elapsedMs * 0.2)
                        $0.lastError = nil
                    }

                    // Evenly space all interpolated frames + the real frame across smoothedUniqueInterval
                    let firstTime = max(now, self.lastScheduledPresentTime + step * 0.85)
                    for (i, buf) in interpBuffers.enumerated() {
                        let t = firstTime + Double(i) * step
                        self.onOutputFrame(PacedFrame(pixelBuffer: buf, presentTime: t, isInterpolated: true, isAlreadyUpscaled: isFused2x))
                    }
                    let realTime = firstTime + Double(interpBuffers.count) * step
                    self.lastScheduledPresentTime = realTime
                    let outCurrent = scaledCurrentBuffer ?? current
                    self.onOutputFrame(PacedFrame(pixelBuffer: outCurrent, presentTime: realTime, isInterpolated: false, isAlreadyUpscaled: isFused2x))
                }

                if let next = self.pendingNextBuffer {
                    self.pendingNextBuffer = nil
                    self.processPairIfPossible(current: next)
                }
            }
        }
    }
}
#endif
