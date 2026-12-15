import CoreMedia
import Foundation
import VideoToolbox

final class H264Decoder: @unchecked Sendable {
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps: Data?
    private var pps: Data?
    private let onDecodedFrame: @Sendable (CVPixelBuffer) -> Void

    init(onDecodedFrame: @escaping @Sendable (CVPixelBuffer) -> Void) {
        self.onDecodedFrame = onDecodedFrame
    }

    deinit {
        invalidateSession()
    }

    func decodeAnnexB(_ annexB: Data) {
        let nalus = splitAnnexBNALUs(annexB)
        var sliceNalus: [Data] = []
        var paramsUpdated = false

        for nalu in nalus {
            guard let firstByte = nalu.first else { continue }
            let nalType = firstByte & 0x1F
            switch nalType {
            case 7:
                if sps != nalu {
                    sps = nalu
                    paramsUpdated = true
                }
            case 8:
                if pps != nalu {
                    pps = nalu
                    paramsUpdated = true
                }
            case 1, 5:
                sliceNalus.append(nalu)
            default:
                break
            }
        }

        if paramsUpdated || session == nil {
            recreateSessionIfReady()
        }

        guard !sliceNalus.isEmpty, let session, let formatDescription else { return }

        var avccData = Data()
        for nalu in sliceNalus {
            var lengthBE = UInt32(nalu.count).bigEndian
            Swift.withUnsafeBytes(of: &lengthBE) { avccData.append(contentsOf: $0) }
            avccData.append(nalu)
        }

        var blockBuffer: CMBlockBuffer?
        let count = avccData.count
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        avccData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: count
            )
        }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = count
        let sampleStatus = CMSampleBufferCreateReady(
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
        guard sampleStatus == noErr, let sampleBuffer else { return }

        let decodeFlags: VTDecodeFrameFlags = []
        var infoFlags = VTDecodeInfoFlags()
        let callback = onDecodedFrame
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: decodeFlags,
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            if status == noErr, let pixelBuffer = imageBuffer {
                callback(pixelBuffer)
            }
        }
    }

    private func recreateSessionIfReady() {
        guard let sps, let pps else { return }
        invalidateSession()

        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsPtr in
            pps.withUnsafeBytes { ppsPtr in
                guard let spsBase = spsPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let ppsBase = ppsPtr.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        guard status == noErr, let desc else { return }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        var newSession: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard sessionStatus == noErr, let newSession else { return }

        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        formatDescription = desc
        session = newSession
    }

    private func invalidateSession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
    }

    private func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var nalus: [Data] = []
        var i = 0
        var naluStart: Int?

        while i < count {
            var startCodeLen = 0
            if i + 3 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                startCodeLen = 4
            } else if i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                startCodeLen = 3
            }

            if startCodeLen > 0 {
                if let start = naluStart, start < i {
                    nalus.append(Data(bytes[start..<i]))
                }
                i += startCodeLen
                naluStart = i
            } else {
                i += 1
            }
        }

        if let start = naluStart, start < count {
            nalus.append(Data(bytes[start..<count]))
        }
        return nalus
    }
}
