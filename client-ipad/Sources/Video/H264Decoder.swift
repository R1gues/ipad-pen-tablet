import CoreMedia
import Foundation
import VideoToolbox

final class H264Decoder: @unchecked Sendable {
    private let lock = NSLock()
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps: Data?
    private var pps: Data?
    private var needsKeyframe = true
    private var lastIdrRequestTime: CFAbsoluteTime = 0

    private let onDecodedFrame: @Sendable (CVPixelBuffer) -> Void
    var onNeedsKeyframe: (@Sendable () -> Void)?

    init(onDecodedFrame: @escaping @Sendable (CVPixelBuffer) -> Void) {
        self.onDecodedFrame = onDecodedFrame
    }

    deinit {
        lock.lock()
        invalidateSessionLocked()
        lock.unlock()
    }

    /// Invalidates the hardware VideoToolbox session (e.g. after iPad wake-from-sleep or reconnect)
    /// so the next incoming keyframe rebuilds a fresh session cleanly.
    func reset() {
        lock.lock()
        invalidateSessionLocked()
        needsKeyframe = true
        lock.unlock()
    }

    func decodeAnnexB(_ annexB: Data) {
        var shouldRequestIdr = false

        lock.lock()
        defer {
            lock.unlock()
            if shouldRequestIdr {
                onNeedsKeyframe?()
            }
        }

        let nalus = splitAnnexBNALUs(annexB)
        var sliceNalus: [Data] = []
        var paramsUpdated = false
        var hasKeyframe = false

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
            case 5:
                hasKeyframe = true
                sliceNalus.append(nalu)
            case 1:
                sliceNalus.append(nalu)
            default:
                break
            }
        }

        if paramsUpdated || session == nil {
            recreateSessionIfReadyLocked()
        }

        if needsKeyframe {
            if hasKeyframe {
                needsKeyframe = false
            } else {
                shouldRequestIdr = shouldThrottleIdrRequestLocked()
                return
            }
        }

        guard !sliceNalus.isEmpty, session != nil, formatDescription != nil else {
            shouldRequestIdr = shouldThrottleIdrRequestLocked()
            return
        }

        let status = submitSlicesLocked(sliceNalus)
        if status != noErr {
            // iOS invalidates VTDecompressionSession when backgrounding or locking the screen
            // (kVTInvalidSessionErr = -12903 / kVTVideoDecoderMalfunctionErr = -12911).
            invalidateSessionLocked()
            needsKeyframe = true

            if hasKeyframe {
                recreateSessionIfReadyLocked()
                if session != nil, submitSlicesLocked(sliceNalus) == noErr {
                    needsKeyframe = false
                    return
                }
            }
            shouldRequestIdr = shouldThrottleIdrRequestLocked()
        }
    }

    private func submitSlicesLocked(_ sliceNalus: [Data]) -> OSStatus {
        guard let session, let formatDescription else { return -1 }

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
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return status }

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
        guard sampleStatus == noErr, let sampleBuffer else { return sampleStatus }

        let decodeFlags: VTDecodeFrameFlags = []
        var infoFlags = VTDecodeInfoFlags()
        let callback = onDecodedFrame
        return VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: decodeFlags,
            infoFlagsOut: &infoFlags
        ) { [weak self] decodeStatus, _, imageBuffer, _, _ in
            if decodeStatus == noErr, let pixelBuffer = imageBuffer {
                callback(pixelBuffer)
            } else if decodeStatus != noErr {
                self?.handleAsyncDecodeFailure()
            }
        }
    }

    private func handleAsyncDecodeFailure() {
        var shouldRequestIdr = false
        lock.lock()
        invalidateSessionLocked()
        needsKeyframe = true
        shouldRequestIdr = shouldThrottleIdrRequestLocked()
        lock.unlock()

        if shouldRequestIdr {
            onNeedsKeyframe?()
        }
    }

    private func shouldThrottleIdrRequestLocked() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastIdrRequestTime >= 0.4 {
            lastIdrRequestTime = now
            return true
        }
        return false
    }

    private func recreateSessionIfReadyLocked() {
        guard let sps, let pps else { return }
        invalidateSessionLocked()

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

    private func invalidateSessionLocked() {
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
