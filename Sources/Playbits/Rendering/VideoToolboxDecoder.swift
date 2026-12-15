import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum VideoCodecType {
    case h264
    case hevc
}

/// Hardware-accelerated Apple VideoToolbox decoder for raw Annex-B H.264 / HEVC streams (e.g. PS4/PS5 via libchiaki).
/// Delivers zero-copy NV12 CVPixelBuffers directly to Playbits' MetalFX renderer.
final class VideoToolboxDecoder {
    var onPixelBuffer: ((CVPixelBuffer) -> Void)?
    var onDecodeError: ((OSStatus) -> Void)?

    private let codec: VideoCodecType
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    init(codec: VideoCodecType) {
        self.codec = codec
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        vps = nil
        sps = nil
        pps = nil
    }

    func decodeAnnexB(_ buffer: UnsafePointer<UInt8>, length: Int) {
        let nalUnits = extractNALUnits(buffer: buffer, length: length)
        guard !nalUnits.isEmpty else { return }

        var avccData = Data(capacity: length + 32)
        var parameterSetsChanged = false

        for nal in nalUnits {
            guard !nal.isEmpty else { continue }
            switch codec {
            case .h264:
                let nalType = nal[0] & 0x1F
                if nalType == 7 { // SPS
                    if sps != nal {
                        sps = nal
                        parameterSetsChanged = true
                    }
                    continue
                } else if nalType == 8 { // PPS
                    if pps != nal {
                        pps = nal
                        parameterSetsChanged = true
                    }
                    continue
                } else if nalType == 6 || nalType == 9 { // SEI / AUD
                    continue
                }
            case .hevc:
                let nalType = (nal[0] >> 1) & 0x3F
                if nalType == 32 { // VPS
                    if vps != nal {
                        vps = nal
                        parameterSetsChanged = true
                    }
                    continue
                } else if nalType == 33 { // SPS
                    if sps != nal {
                        sps = nal
                        parameterSetsChanged = true
                    }
                    continue
                } else if nalType == 34 { // PPS
                    if pps != nal {
                        pps = nal
                        parameterSetsChanged = true
                    }
                    continue
                } else if nalType == 35 || nalType == 39 || nalType == 40 { // AUD / SEI
                    continue
                }
            }

            var lenBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avccData.append(contentsOf: $0) }
            avccData.append(nal)
        }

        if parameterSetsChanged || session == nil {
            rebuildSessionIfReady()
        }

        guard !avccData.isEmpty, let session, let formatDescription else { return }

        var blockBuffer: CMBlockBuffer?
        let count = avccData.count
        let status = avccData.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            var bb: CMBlockBuffer?
            let createStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: count,
                flags: 0,
                blockBufferOut: &bb
            )
            guard createStatus == kCMBlockBufferNoErr, let bb else { return createStatus }
            let replaceStatus = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: bb,
                offsetIntoDestination: 0,
                dataLength: count
            )
            blockBuffer = bb
            return replaceStatus
        }
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = count
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        var flagsOut: VTDecodeInfoFlags = []
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: &flagsOut
        ) { [weak self] status, _, imageBuffer, _, _ in
            if status != noErr {
                self?.onDecodeError?(status)
                return
            }
            guard let imageBuffer else { return }
            self?.onPixelBuffer?(imageBuffer)
        }
    }

    private func rebuildSessionIfReady() {
        var fmtDesc: CMVideoFormatDescription?
        let status: OSStatus

        switch codec {
        case .h264:
            guard let sps, let pps else { return }
            status = sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    let ptrs: [UnsafePointer<UInt8>] = [
                        spsRaw.bindMemory(to: UInt8.self).baseAddress!,
                        ppsRaw.bindMemory(to: UInt8.self).baseAddress!,
                    ]
                    let sizes = [sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &fmtDesc
                    )
                }
            }
        case .hevc:
            guard let vps, let sps, let pps else { return }
            status = vps.withUnsafeBytes { vpsRaw in
                sps.withUnsafeBytes { spsRaw in
                    pps.withUnsafeBytes { ppsRaw in
                        let ptrs: [UnsafePointer<UInt8>] = [
                            vpsRaw.bindMemory(to: UInt8.self).baseAddress!,
                            spsRaw.bindMemory(to: UInt8.self).baseAddress!,
                            ppsRaw.bindMemory(to: UInt8.self).baseAddress!,
                        ]
                        let sizes = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: ptrs,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &fmtDesc
                        )
                    }
                }
            }
        }

        guard status == noErr, let fmtDesc else { return }
        if let existing = session {
            VTDecompressionSessionInvalidate(existing)
        }
        formatDescription = fmtDesc

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fmtDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        if createStatus == noErr, let newSession {
            VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = newSession
        }
    }

    private func extractNALUnits(buffer: UnsafePointer<UInt8>, length: Int) -> [Data] {
        var result: [Data] = []
        var i = 0
        var nalStart = -1

        while i < length {
            var scLen = 0
            if i + 3 < length && buffer[i] == 0 && buffer[i + 1] == 0 && buffer[i + 2] == 0 && buffer[i + 3] == 1 {
                scLen = 4
            } else if i + 2 < length && buffer[i] == 0 && buffer[i + 1] == 0 && buffer[i + 2] == 1 {
                scLen = 3
            }

            if scLen > 0 {
                if nalStart >= 0 && i > nalStart {
                    result.append(Data(bytes: buffer.advanced(by: nalStart), count: i - nalStart))
                }
                i += scLen
                nalStart = i
            } else {
                i += 1
            }
        }

        if nalStart >= 0 && length > nalStart {
            result.append(Data(bytes: buffer.advanced(by: nalStart), count: length - nalStart))
        }
        return result
    }
}
