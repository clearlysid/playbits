import AVFoundation
import Foundation

/// Low-latency PCM audio player for decoded Opus frames from PlayStation Remote Play.
final class PCMStreamAudioPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var isRunning = false

    func configure(sampleRate: Double, channels: UInt32) {
        stop()
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: false) else {
            return
        }
        format = fmt
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: fmt)
        try? engine.start()
        playerNode.play()
        isRunning = true
    }

    func enqueueInt16Interleaved(_ samples: UnsafePointer<Int16>, frameCount: Int, channels: Int) {
        guard isRunning, let format, frameCount > 0, channels > 0 else { return }
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else { return }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        if let channelData = pcmBuffer.floatChannelData {
            let scale: Float = 1.0 / 32768.0
            for ch in 0..<min(channels, Int(format.channelCount)) {
                let dst = channelData[ch]
                for f in 0..<frameCount {
                    dst[f] = Float(samples[f * channels + ch]) * scale
                }
            }
        }

        playerNode.scheduleBuffer(pcmBuffer, completionHandler: nil)
    }

    func stop() {
        if isRunning {
            playerNode.stop()
            engine.stop()
            isRunning = false
        }
    }
}
