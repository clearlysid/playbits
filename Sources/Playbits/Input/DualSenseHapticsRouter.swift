import Foundation
#if os(macOS)
import CoreAudio
import IOKit.hid
#endif

/// Routes PS5 DualSense HD haptic PCM waveforms directly to a USB-connected DualSense
/// controller's voice-coil actuators (CoreAudio channels 3 & 4) on macOS using a direct
/// CoreAudio `AudioDeviceIOProc`.
///
/// When a DualSense is connected over Bluetooth or on iPadOS (where the 4-channel USB
/// haptic audio endpoint is unavailable), `enqueue(_:)` returns `false` so callers can
/// fall back to stereo `CoreHaptics`.
final class DualSenseHapticsRouter {
    #if os(macOS)
    private let lock = NSLock()
    private var deviceID: AudioDeviceID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var outputSampleRate: Double = 48_000
    private var isRunning = false

    // Interleaved stereo Float32 ring buffer at `outputSampleRate`
    private let ringCapacityFrames = 48_000 / 2 // 500ms max buffer
    private var ringBuffer: [Float]
    private var ringReadFrame = 0
    private var ringWriteFrame = 0
    private var ringBufferedFrames = 0

    // Linear resampler state (e.g. 3000 Hz -> 48000 Hz)
    private var lastSampleL: Float = 0
    private var lastSampleR: Float = 0
    private var hasLastSample = false

    private var devicesListenerInstalled = false
    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?

    init() {
        ringBuffer = [Float](repeating: 0, count: ringCapacityFrames * 2)
        installDeviceChangeListener()
        refreshDevice()
    }

    deinit {
        removeDeviceChangeListener()
        teardownIOProc()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRunning && ioProcID != nil
    }

    /// Re-scans CoreAudio output devices for a USB DualSense (4+ output channels).
    func refreshDevice() {
        let found = Self.findDualSenseAudioDevice()
        lock.lock()
        let current = deviceID
        let running = isRunning
        lock.unlock()

        if let found {
            if found.id == current && running {
                return
            }
            teardownIOProc()
            setupIOProc(deviceID: found.id, sampleRate: found.sampleRate)
        } else if current != kAudioObjectUnknown {
            teardownIOProc()
        }
    }

    /// Clears queued haptic samples.
    func reset() {
        lock.lock()
        ringReadFrame = 0
        ringWriteFrame = 0
        ringBufferedFrames = 0
        hasLastSample = false
        lastSampleL = 0
        lastSampleR = 0
        lock.unlock()
    }

    /// Synthesizes a stereo voice-coil burst for legacy rumble events (e.g. PS4 games on PS5 or Xbox)
    /// without invoking CoreHaptics (which would lock the USB DualSense out of audio-haptics mode).
    @discardableResult
    func enqueueRumble(_ event: RumbleEvent) -> Bool {
        lock.lock()
        guard isRunning, ioProcID != nil else {
            lock.unlock()
            return false
        }
        lock.unlock()

        let leftAmp = max(0.0, min(1.0, event.leftMotor))
        let rightAmp = max(0.0, min(1.0, event.rightMotor))
        guard max(leftAmp, rightAmp) > 0.01 else { return true }

        let sampleRate: Double = 3000.0
        let durationSec = max(0.03, min(0.25, Double(event.durationMs) / 1000.0))
        let frameCount = Int(sampleRate * durationSec)
        var samples = [Int16](repeating: 0, count: frameCount * 2)
        let twoPi = 2.0 * Double.pi
        for i in 0..<frameCount {
            let t = Double(i) / sampleRate
            let lVal = sin(twoPi * 65.0 * t) * Double(leftAmp) * 28000.0
            let rVal = sin(twoPi * 160.0 * t) * Double(rightAmp) * 28000.0
            samples[i * 2] = Int16(max(-32767, min(32767, lVal)))
            samples[i * 2 + 1] = Int16(max(-32767, min(32767, rVal)))
        }
        return enqueue(HapticAudioFrame(samples: samples, sampleRate: sampleRate, channels: 2, intensityScale: 1.0))
    }

    /// Enqueues a haptic PCM frame to the USB DualSense actuators.
    /// Returns `true` if routed to a live USB DualSense audio endpoint, `false` otherwise.
    @discardableResult
    func enqueue(_ frame: HapticAudioFrame) -> Bool {
        lock.lock()
        guard isRunning, ioProcID != nil else {
            lock.unlock()
            return false
        }
        let targetRate = outputSampleRate
        lock.unlock()

        let srcChannels = max(1, frame.channels)
        let srcFrames = frame.samples.count / srcChannels
        guard srcFrames > 0, frame.sampleRate > 0 else { return true }

        let gain = max(0.0, min(1.0, frame.intensityScale)) / 32768.0
        let ratio = targetRate / frame.sampleRate

        lock.lock()
        defer { lock.unlock() }
        guard isRunning else { return false }

        // Keep latency tight: if the ring buffer accumulated >80ms, drop stale backlog
        let maxLatencyFrames = Int(targetRate * 0.08)
        if ringBufferedFrames > maxLatencyFrames {
            let drop = ringBufferedFrames - Int(targetRate * 0.02)
            ringReadFrame = (ringReadFrame + drop) % ringCapacityFrames
            ringBufferedFrames -= drop
        }

        var prevL = hasLastSample ? lastSampleL : (Float(frame.samples[0]) * gain)
        var prevR = hasLastSample ? lastSampleR : (Float(frame.samples[srcChannels > 1 ? 1 : 0]) * gain)

        let outCountPerSrc = max(1, Int(ratio.rounded()))
        for i in 0..<srcFrames {
            let curL = Float(frame.samples[i * srcChannels]) * gain
            let curR = Float(frame.samples[i * srcChannels + (srcChannels > 1 ? 1 : 0)]) * gain

            for step in 0..<outCountPerSrc {
                let t = Float(step + 1) / Float(outCountPerSrc)
                let sampleL = prevL + (curL - prevL) * t
                let sampleR = prevR + (curR - prevR) * t

                if ringBufferedFrames < ringCapacityFrames {
                    let idx = ringWriteFrame * 2
                    ringBuffer[idx] = sampleL
                    ringBuffer[idx + 1] = sampleR
                    ringWriteFrame = (ringWriteFrame + 1) % ringCapacityFrames
                    ringBufferedFrames += 1
                }
            }

            prevL = curL
            prevR = curR
        }

        lastSampleL = prevL
        lastSampleR = prevR
        hasLastSample = true
        return true
    }

    // MARK: - CoreAudio Device Discovery & Direct IOProc Setup

    private struct DualSenseAudioDevice {
        let id: AudioDeviceID
        let sampleRate: Double
        let channels: UInt32
    }

    private static func findDualSenseAudioDevice() -> DualSenseAudioDevice? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return nil
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return nil
        }

        for id in deviceIDs {
            guard let name = deviceName(for: id) else { continue }
            guard name.lowercased().contains("dualsense") else { continue }
            let outChannels = outputChannelCount(for: id)
            guard outChannels >= 4 else { continue }
            let rate = nominalSampleRate(for: id) ?? 48_000
            return DualSenseAudioDevice(id: id, sampleRate: rate, channels: outChannels)
        }
        return nil
    }

    private static func deviceName(for deviceID: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfName) == noErr,
              let name = cfName?.takeRetainedValue() as String? else {
            return nil
        }
        return name
    }

    private static func outputChannelCount(for deviceID: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, rawPtr) == noErr else {
            return 0
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        var total: UInt32 = 0
        for buf in bufferList {
            total += buf.mNumberChannels
        }
        return total
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr, rate > 0 else {
            return nil
        }
        return rate
    }

    private func setupIOProc(deviceID: AudioDeviceID, sampleRate: Double) {
        // macOS defaults the DualSense USB audio device's master output volume to 0.0,
        // which completely silences channels 3 & 4 (voice-coil actuators). Unmute & raise to 1.0.
        Self.ensureOutputVolumeEnabled(for: deviceID)

        // Ensure DualSense USB audio haptic channels 3 & 4 are powered & not locked into legacy rumble
        enableUSBHapticAudioViaHID()

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) { [weak self] _, _, _, outData, _ in
            self?.renderIOProc(outData: outData)
        }
        guard createStatus == noErr, let procID else {
            return
        }

        let startStatus = AudioDeviceStart(deviceID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, procID)
            return
        }

        lock.lock()
        self.deviceID = deviceID
        self.ioProcID = procID
        self.outputSampleRate = sampleRate
        self.isRunning = true
        self.ringReadFrame = 0
        self.ringWriteFrame = 0
        self.ringBufferedFrames = 0
        self.hasLastSample = false
        lock.unlock()
    }

    private static func ensureOutputVolumeEnabled(for deviceID: AudioDeviceID) {
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        if AudioObjectIsPropertySettable(deviceID, &muteAddr, &isSettable) == noErr, isSettable.boolValue {
            var mute: UInt32 = 0
            AudioObjectSetPropertyData(deviceID, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute)
        }

        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        isSettable = false
        if AudioObjectIsPropertySettable(deviceID, &volAddr, &isSettable) == noErr, isSettable.boolValue {
            var currentVol: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            let gotVol = AudioObjectGetPropertyData(deviceID, &volAddr, 0, nil, &size, &currentVol) == noErr
            if !gotVol || currentVol < 0.05 {
                var fullVol: Float32 = 1.0
                AudioObjectSetPropertyData(deviceID, &volAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &fullVol)
            }
        }
    }

    /// Sends a non-exclusive USB HID Output Report 0x02 to the DualSense with legacy rumble bits
    /// (0x01 / 0x02) cleared, power_save_control = 0 (all powered on), and motor_power_level = 0 (100%).
    func enableUSBHapticAudioViaHID() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [
            [kIOHIDVendorIDKey as String: 0x054C, kIOHIDProductIDKey as String: 0x0CE6], // DualSense
            [kIOHIDVendorIDKey as String: 0x054C, kIOHIDProductIDKey as String: 0x0DF2], // DualSense Edge
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            return
        }
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

        guard let deviceSet = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !deviceSet.isEmpty else {
            return
        }

        var report = [UInt8](repeating: 0, count: 48)
        report[0] = 0x02
        report[1] = 0x00        // keep 0x01 (rumble) and 0x02 (haptics_select) cleared for USB audio haptics
        report[2] = 0x02 | 0x40 // power_save_control=0 (all on) | motor_power_level=0 (100%)
        report[10] = 0x00
        report[37] = 0x00

        for device in deviceSet {
            let transport = IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String ?? ""
            guard transport.lowercased().contains("usb") else { continue }
            _ = report.withUnsafeBufferPointer { ptr -> IOReturn in
                guard let base = ptr.baseAddress else { return kIOReturnBadArgument }
                return IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(0x02), base, report.count)
            }
        }
    }

    private func teardownIOProc() {
        lock.lock()
        let devID = deviceID
        let procID = ioProcID
        deviceID = kAudioObjectUnknown
        ioProcID = nil
        isRunning = false
        ringReadFrame = 0
        ringWriteFrame = 0
        ringBufferedFrames = 0
        hasLastSample = false
        lock.unlock()

        if let procID, devID != kAudioObjectUnknown {
            AudioDeviceStop(devID, procID)
            AudioDeviceDestroyIOProcID(devID, procID)
        }
    }

    private func renderIOProc(outData: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: outData))

        // Zero all output buffers first (channels 0 & 1 stay silent)
        for i in 0..<buffers.count {
            if let data = buffers[i].mData {
                memset(data, 0, Int(buffers[i].mDataByteSize))
            }
        }

        // Non-blocking tryLock on the real-time audio thread
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard ringBufferedFrames > 0 else { return }

        if buffers.count == 1, let buf = buffers.first, let mData = buf.mData {
            // Interleaved 4+ channel Float32 hardware buffer (standard for USB DualSense on macOS)
            let ch = Int(buf.mNumberChannels)
            guard ch >= 4 else { return }
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = totalFloats / ch
            let available = min(frameCount, ringBufferedFrames)
            let ptr = mData.assumingMemoryBound(to: Float.self)
            for f in 0..<available {
                let idx = ringReadFrame * 2
                ptr[f * ch + 2] = ringBuffer[idx]
                ptr[f * ch + 3] = ringBuffer[idx + 1]
                ringReadFrame = (ringReadFrame + 1) % ringCapacityFrames
            }
            ringBufferedFrames -= available
        } else if buffers.count >= 4,
                  let ch2 = buffers[2].mData?.assumingMemoryBound(to: Float.self),
                  let ch3 = buffers[3].mData?.assumingMemoryBound(to: Float.self) {
            // Non-interleaved fallback
            let frameCount = Int(buffers[2].mDataByteSize) / MemoryLayout<Float>.size
            let available = min(frameCount, ringBufferedFrames)
            for f in 0..<available {
                let idx = ringReadFrame * 2
                ch2[f] = ringBuffer[idx]
                ch3[f] = ringBuffer[idx + 1]
                ringReadFrame = (ringReadFrame + 1) % ringCapacityFrames
            }
            ringBufferedFrames -= available
        }
    }

    private func installDeviceChangeListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshDevice()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.global(qos: .utility),
            block
        )
        if status == noErr {
            devicesListenerBlock = block
            devicesListenerInstalled = true
        }
    }

    private func removeDeviceChangeListener() {
        guard devicesListenerInstalled, let block = devicesListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.global(qos: .utility),
            block
        )
        devicesListenerInstalled = false
        devicesListenerBlock = nil
    }
    #else
    var isActive: Bool { false }
    func refreshDevice() {}
    func reset() {}
    func enableUSBHapticAudioViaHID() {}
    @discardableResult
    func enqueue(_ frame: HapticAudioFrame) -> Bool { false }
    @discardableResult
    func enqueueRumble(_ event: RumbleEvent) -> Bool { false }
    #endif
}
