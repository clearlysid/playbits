import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

#if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
/// Low-latency Neural Super-Resolution scaler backed by Apple's `VTLowLatencySuperResolutionScalerConfiguration`.
/// Encodes directly into the renderer's `MTLCommandBuffer` with zero extra GPU synchronization hops.
@available(macOS 26.0, iOS 26.0, *)
final class NeuralSuperResolver {
    private let setupQueue = DispatchQueue(label: "com.playbits.neuralsr.setup", qos: .userInitiated)
    private let lock = NSLock()

    private var processor: VTFrameProcessor?
    private var pool: CVPixelBufferPool?
    private var configuredWidth = 0
    private var configuredHeight = 0
    private var configuredFormat: OSType = 0
    private var configuredScale: Float = 1.0
    private var isStarting = false
    private var failedKey: String?
    private var frameCounter: Int64 = 0

    var activeScaleFactor: Float {
        lock.lock()
        let s = processor != nil ? configuredScale : 1.0
        lock.unlock()
        return s
    }

    var statusLabel: String {
        lock.lock()
        defer { lock.unlock() }
        if processor != nil {
            return String(format: "Neural %.1f×", configuredScale)
        }
        if isStarting {
            return "Neural (loading…)"
        }
        return "Neural (fallback)"
    }

    deinit {
        reset()
    }

    func reset() {
        lock.lock()
        let old = processor
        processor = nil
        pool = nil
        configuredWidth = 0
        configuredHeight = 0
        configuredFormat = 0
        configuredScale = 1.0
        isStarting = false
        failedKey = nil
        lock.unlock()
        old?.endSession()
    }

    /// Encodes Neural Super-Resolution into `commandBuffer` if ready for the source buffer's geometry/format.
    /// Returns the upscaled `CVPixelBuffer` (valid once `commandBuffer` executes), or `nil` while loading/unsupported.
    func encodeIfReady(
        sourceBuffer: CVPixelBuffer,
        commandBuffer: MTLCommandBuffer
    ) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(sourceBuffer)
        let height = CVPixelBufferGetHeight(sourceBuffer)
        let format = CVPixelBufferGetPixelFormatType(sourceBuffer)
        guard width > 0, height > 0 else { return nil }

        let key = "\(width)x\(height)_\(format)"

        lock.lock()
        if let proc = processor,
           let pool = pool,
           configuredWidth == width,
           configuredHeight == height,
           configuredFormat == format {
            frameCounter += 1
            let pts = CMTime(value: frameCounter, timescale: 120)
            lock.unlock()

            var destBuffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destBuffer)
            guard status == kCVReturnSuccess,
                  let destBuffer,
                  let srcFrame = VTFrameProcessorFrame(buffer: sourceBuffer, presentationTimeStamp: pts),
                  let dstFrame = VTFrameProcessorFrame(buffer: destBuffer, presentationTimeStamp: pts)
            else {
                return nil
            }

            let params = VTLowLatencySuperResolutionScalerParameters(
                sourceFrame: srcFrame,
                destinationFrame: dstFrame
            )
            proc.process(with: commandBuffer, parameters: params)
            return destBuffer
        }

        let shouldStart = !isStarting && failedKey != key
        if shouldStart {
            isStarting = true
        }
        lock.unlock()

        if shouldStart {
            startSessionAsync(width: width, height: height, format: format, key: key)
        }
        return nil
    }

    private func startSessionAsync(width: Int, height: Int, format: OSType, key: String) {
        setupQueue.async { [weak self] in
            guard let self else { return }

            let supportedScales = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(
                frameWidth: width,
                frameHeight: height
            )
            // Prefer 2.0x if supported, otherwise the highest available scale factor > 1.0
            let chosenScale: Float? = supportedScales.contains(2.0)
                ? 2.0
                : supportedScales.filter { $0 > 1.0 }.max()

            guard let scale = chosenScale else {
                self.lock.lock()
                self.isStarting = false
                self.failedKey = key
                self.lock.unlock()
                return
            }

            let config = VTLowLatencySuperResolutionScalerConfiguration(
                frameWidth: width,
                frameHeight: height,
                scaleFactor: scale
            )

            let proc = VTFrameProcessor()
            do {
                try proc.startSession(configuration: config)
            } catch {
                print("[NeuralSuperResolver] Failed to start session (\(width)x\(height) @ \(scale)x): \(error)")
                self.lock.lock()
                self.isStarting = false
                self.failedKey = key
                self.lock.unlock()
                return
            }

            let dstW = Int(round(Float(width) * scale))
            let dstH = Int(round(Float(height) * scale))
            let desiredAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: dstW,
                kCVPixelBufferHeightKey as String: dstH,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            var resolvedDict: CFDictionary?
            let resStatus = CVPixelBufferCreateResolvedAttributesDictionary(
                kCFAllocatorDefault,
                [config.destinationPixelBufferAttributes as CFDictionary, desiredAttrs as CFDictionary] as CFArray,
                &resolvedDict
            )

            var newPool: CVPixelBufferPool?
            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 4
            ]
            let poolStatus = CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttrs as CFDictionary,
                (resStatus == kCVReturnSuccess ? resolvedDict : desiredAttrs as CFDictionary),
                &newPool
            )
            guard poolStatus == kCVReturnSuccess, let newPool else {
                proc.endSession()
                self.lock.lock()
                self.isStarting = false
                self.failedKey = key
                self.lock.unlock()
                return
            }

            self.lock.lock()
            let oldProc = self.processor
            self.processor = proc
            self.pool = newPool
            self.configuredWidth = width
            self.configuredHeight = height
            self.configuredFormat = format
            self.configuredScale = scale
            self.isStarting = false
            self.failedKey = nil
            self.lock.unlock()

            oldProc?.endSession()
        }
    }
}
#endif
