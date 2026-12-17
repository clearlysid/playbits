import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

enum FrameInterpolatorSupport {
    static var isSupported: Bool {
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
}

#if !targetEnvironment(simulator) && (os(macOS) || compiler(>=6.2))
/// Hardware-accelerated 2x optical-flow frame generator backed by VideoToolbox's `VTFrameProcessor`.
/// Synthesizes an intermediate frame at t=0.5 between consecutive decoded CVPixelBuffers and paces
/// output evenly (e.g. 60 fps -> 120 fps on ProMotion, 30 fps -> 60 fps).
@available(macOS 15.4, iOS 26.0, *)
final class FrameInterpolator {
    private let queue = DispatchQueue(label: "com.playbits.framegen", qos: .userInteractive)
    private let onOutputFrame: (CVPixelBuffer) -> Void

    private var processor: VTFrameProcessor?
    private var pool: CVPixelBufferPool?
    private var configuredWidth = 0
    private var configuredHeight = 0
    private var configuredFormat: OSType = 0

    private var previousBuffer: CVPixelBuffer?
    private var previousArrivalTime: CFTimeInterval = 0
    private var smoothedInterval: CFTimeInterval = 1.0 / 60.0
    private var frameIndex: Int64 = 0
    private var generation: UInt64 = 0
    private var isProcessing = false
    private var pendingTeardown = false
    private var needsRandomSubmission = true

    init(onOutputFrame: @escaping (CVPixelBuffer) -> Void) {
        self.onOutputFrame = onOutputFrame
    }

    deinit {
        processor?.endSession()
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

    private func resetLocked() {
        generation &+= 1
        previousBuffer = nil
        previousArrivalTime = 0
        needsRandomSubmission = true
        if isProcessing {
            // Defer endSession() until the in-flight VTFrameProcessor completion fires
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
        configuredWidth = 0
        configuredHeight = 0
        configuredFormat = 0
    }

    private func ensureSession(width: Int, height: Int, pixelFormat: OSType) -> Bool {
        if processor != nil,
           pool != nil,
           configuredWidth == width,
           configuredHeight == height,
           configuredFormat == pixelFormat {
            return true
        }

        processor?.endSession()
        processor = nil
        pool = nil

        guard let config = VTFrameRateConversionConfiguration(
            frameWidth: width,
            frameHeight: height,
            usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: .revision1
        ) else {
            return false
        }

        let proc = VTFrameProcessor()
        do {
            try proc.startSession(configuration: config)
        } catch {
            print("[FrameInterpolator] Failed to start VTFrameProcessor session: \(error)")
            return false
        }

        // Resolve destination CVPixelBuffer attributes with Metal compatibility + matching format
        let desiredAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var resolvedDict: CFDictionary?
        let status = CVPixelBufferCreateResolvedAttributesDictionary(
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
            (status == kCVReturnSuccess ? resolvedDict : desiredAttrs as CFDictionary),
            &newPool
        )
        guard poolStatus == kCVReturnSuccess, let newPool else {
            proc.endSession()
            return false
        }

        self.processor = proc
        self.pool = newPool
        self.configuredWidth = width
        self.configuredHeight = height
        self.configuredFormat = pixelFormat
        self.needsRandomSubmission = true
        return true
    }

    private func handleIncomingFrame(_ current: CVPixelBuffer, arrival: CFTimeInterval) {
        let width = CVPixelBufferGetWidth(current)
        let height = CVPixelBufferGetHeight(current)
        let format = CVPixelBufferGetPixelFormatType(current)
        guard width > 0, height > 0 else { return }

        generation &+= 1
        let myGen = generation

        // Update smoothed source frame interval (clamped to 15..120 fps range)
        if previousArrivalTime > 0 {
            let dt = arrival - previousArrivalTime
            if dt >= (1.0 / 130.0) && dt <= (1.0 / 12.0) {
                smoothedInterval = smoothedInterval * 0.8 + dt * 0.2
            }
        }
        previousArrivalTime = arrival

        guard !isProcessing,
              let prev = previousBuffer,
              CVPixelBufferGetWidth(prev) == width,
              CVPixelBufferGetHeight(prev) == height,
              CVPixelBufferGetPixelFormatType(prev) == format,
              ensureSession(width: width, height: height, pixelFormat: format),
              let processor,
              let pool else {
            // First frame, resolution switch, or processor busy: pass through immediately
            previousBuffer = current
            needsRandomSubmission = true
            onOutputFrame(current)
            return
        }

        var destBuffer: CVPixelBuffer?
        let allocStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destBuffer)
        guard allocStatus == kCVReturnSuccess, let destBuffer else {
            previousBuffer = current
            onOutputFrame(current)
            return
        }

        let timescale: CMTimeScale = 6000
        let prevPTS = CMTime(value: frameIndex * 100, timescale: timescale)
        let midPTS = CMTime(value: frameIndex * 100 + 50, timescale: timescale)
        let currPTS = CMTime(value: (frameIndex + 1) * 100, timescale: timescale)
        frameIndex += 1

        guard
            let srcFrame = VTFrameProcessorFrame(buffer: prev, presentationTimeStamp: prevPTS),
            let nextFrame = VTFrameProcessorFrame(buffer: current, presentationTimeStamp: currPTS),
            let dstFrame = VTFrameProcessorFrame(buffer: destBuffer, presentationTimeStamp: midPTS)
        else {
            previousBuffer = current
            onOutputFrame(current)
            return
        }

        let mode: VTFrameRateConversionParameters.SubmissionMode =
            needsRandomSubmission ? .random : .sequential
        needsRandomSubmission = false

        guard let params = VTFrameRateConversionParameters(
            sourceFrame: srcFrame,
            nextFrame: nextFrame,
            opticalFlow: nil,
            interpolationPhase: [0.5],
            submissionMode: mode,
            destinationFrames: [dstFrame]
        ) else {
            previousBuffer = current
            onOutputFrame(current)
            return
        }

        previousBuffer = current
        isProcessing = true
        let halfInterval = smoothedInterval * 0.5
        let submitTime = CACurrentMediaTime()

        processor.process(parameters: params) { _, error in
            self.queue.async {
                self.isProcessing = false

                if self.pendingTeardown {
                    self.teardownSessionLocked()
                    return
                }

                // If a newer source frame already arrived, skip stale output
                guard self.generation == myGen else { return }

                if let error {
                    print("[FrameInterpolator] process error: \(error.localizedDescription)")
                    self.needsRandomSubmission = true
                    self.onOutputFrame(current)
                    return
                }

                // 1. Present interpolated mid-frame immediately
                self.onOutputFrame(destBuffer)

                // 2. Schedule real frame halfway to the next source frame
                let elapsed = CACurrentMediaTime() - submitTime
                let remaining = max(0.001, halfInterval - elapsed)
                self.queue.asyncAfter(deadline: .now() + remaining) { [weak self] in
                    guard let self, self.generation == myGen else { return }
                    self.onOutputFrame(current)
                }
            }
        }
    }
}
#endif
