import CoreMedia
import Foundation

/// Errors raised while converting NAL bitstreams or constructing CoreMedia format/sample buffers.
public enum NALFormatError: Error, Sendable, Equatable {
    case missingParameterSets(VideoCodecType)
    case unsupportedCodec(VideoCodecType)
    case emptyPayload
    case formatDescriptionFailed(OSStatus)
    case blockBufferFailed(OSStatus)
    case sampleBufferFailed(OSStatus)
}

/// Extracted parameter set tuple for H.264 (`SPS`, `PPS`) and H.265 (`VPS`, `SPS`, `PPS`).
public struct ParameterSetBundle: Sendable, Equatable {
    public let codec: VideoCodecType
    public let vps: Data?
    public let sps: Data?
    public let pps: Data?
    public let width: Int?
    public let height: Int?

    public init(
        codec: VideoCodecType,
        vps: Data? = nil,
        sps: Data? = nil,
        pps: Data? = nil,
        width: Int? = nil,
        height: Int? = nil
    ) {
        self.codec = codec
        self.vps = vps
        self.sps = sps
        self.pps = pps
        self.width = width
        self.height = height
    }

    public var isCompleteForFormatDescription: Bool {
        switch codec {
        case .h264:
            return !(sps?.isEmpty ?? true) && !(pps?.isEmpty ?? true)
        case .h265:
            return !(vps?.isEmpty ?? true) && !(sps?.isEmpty ?? true) && !(pps?.isEmpty ?? true)
        default:
            return false
        }
    }
}

/// Prepared video access unit ready for CoreMedia (`AVSampleBufferDisplayLayer`, `VTDecompressionSession`, `AVAssetWriter`).
public struct PreparedSamplePayload: Sendable, Equatable {
    public let parameterSets: ParameterSetBundle
    public let lengthPrefixedData: Data
    public let containsIDR: Bool

    public init(parameterSets: ParameterSetBundle, lengthPrefixedData: Data, containsIDR: Bool) {
        self.parameterSets = parameterSets
        self.lengthPrefixedData = lengthPrefixedData
        self.containsIDR = containsIDR
    }
}

/// Tracks active parameter sets & dimensions to detect Sub <-> Main stream switches or resolution changes.
public struct ParameterSetTracker: Sendable, Equatable {
    public private(set) var activeBundle: ParameterSetBundle?

    public init() {}

    /// Updates tracked parameter sets and returns `true` if the decoder / format description must be re-initialized.
    public mutating func updateIfNeeded(with candidate: ParameterSetBundle) -> Bool {
        guard candidate.isCompleteForFormatDescription else { return false }
        guard let current = activeBundle else {
            activeBundle = candidate
            return true
        }
        let changed = current.codec != candidate.codec
            || current.vps != candidate.vps
            || current.sps != candidate.sps
            || current.pps != candidate.pps
            || (candidate.width != nil && candidate.width != current.width)
            || (candidate.height != nil && candidate.height != current.height)
        if changed {
            activeBundle = candidate
        }
        return changed
    }

    public mutating func reset() {
        activeBundle = nil
    }
}

/// Pure-Swift converter between Annex-B (`0x000001` / `0x00000001`) and AVCC/HVCC 4-byte
/// big-endian length-prefixed NAL streams, plus CoreMedia format/sample buffer builders.
public enum NALFormatConverter: Sendable {
    private static let annexB4ByteStart = Data([0x00, 0x00, 0x00, 0x01])

    // MARK: - Annex-B <-> AVCC/HVCC Conversion

    /// Splits an Annex-B byte stream (`0x000001` and `0x00000001` start codes) into raw NAL units.
    public static func splitAnnexBNALUnits(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        return data.withUnsafeBytes { raw -> [Data] in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            let count = raw.count
            var nalUnits: [Data] = []

            var i = 0
            var currentNALStart: Int?

            while i < count {
                let startCodeLen = annexBStartCodeLength(base: base, index: i, count: count)
                if startCodeLen > 0 {
                    if let start = currentNALStart, start < i {
                        nalUnits.append(Data(bytes: base + start, count: i - start))
                    }
                    i += startCodeLen
                    currentNALStart = i
                } else {
                    i += 1
                }
            }

            if let start = currentNALStart, start < count {
                nalUnits.append(Data(bytes: base + start, count: count - start))
            } else if currentNALStart == nil && count > 0 {
                // Input has no Annex-B start codes: treat entire buffer as a single raw NALU.
                nalUnits.append(data)
            }

            return nalUnits.filter { !$0.isEmpty }
        }
    }

    /// Strips any leading Annex-B start code (`0x000001` or `0x00000001`) from a single parameter-set NALU.
    public static func strippingStartCode(_ data: Data) -> Data {
        guard data.count >= 3 else { return data }
        return data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data }
            let scLen = annexBStartCodeLength(base: base, index: 0, count: raw.count)
            if scLen > 0 {
                return Data(bytes: base + scLen, count: raw.count - scLen)
            }
            return data
        }
    }

    /// Converts an Annex-B stream directly into 4-byte big-endian length-prefixed AVCC/HVCC data.
    public static func annexBToLengthPrefixed(_ data: Data) -> Data {
        let nalUnits = splitAnnexBNALUnits(data)
        return nalUnitsToLengthPrefixed(nalUnits)
    }

    /// Encodes raw NAL units into 4-byte big-endian length-prefixed AVCC/HVCC format.
    public static func nalUnitsToLengthPrefixed(_ nalUnits: [Data]) -> Data {
        var totalBytes = 0
        for nalu in nalUnits where !nalu.isEmpty {
            totalBytes += 4 + nalu.count
        }
        guard totalBytes > 0 else { return Data() }

        var output = Data()
        output.reserveCapacity(totalBytes)
        for nalu in nalUnits where !nalu.isEmpty {
            var bigLen = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &bigLen) { output.append(contentsOf: $0) }
            output.append(nalu)
        }
        return output
    }

    /// Converts 4-byte big-endian length-prefixed AVCC/HVCC data back into an Annex-B stream (`0x00000001`).
    public static func lengthPrefixedToAnnexB(_ data: Data) -> Data {
        let nalUnits = splitLengthPrefixedNALUnits(data)
        guard !nalUnits.isEmpty else { return Data() }
        var total = 0
        for nalu in nalUnits {
            total += 4 + nalu.count
        }
        var output = Data()
        output.reserveCapacity(total)
        for nalu in nalUnits {
            output.append(annexB4ByteStart)
            output.append(nalu)
        }
        return output
    }

    /// Splits a 4-byte big-endian length-prefixed AVCC/HVCC buffer into raw NAL units.
    public static func splitLengthPrefixedNALUnits(_ data: Data) -> [Data] {
        guard data.count >= 4 else { return [] }
        var nalUnits: [Data] = []
        var offset = data.startIndex
        while offset + 4 <= data.endIndex {
            let len = (Int(data[offset]) << 24)
                | (Int(data[offset + 1]) << 16)
                | (Int(data[offset + 2]) << 8)
                | Int(data[offset + 3])
            offset += 4
            guard len > 0, offset + len <= data.endIndex else { break }
            nalUnits.append(data.subdata(in: offset..<(offset + len)))
            offset += len
        }
        return nalUnits
    }

    // MARK: - Parameter Set Extraction & Preparation

    /// Parses raw Annex-B (or raw NALU) packet bytes, extracts H.264/H.265 parameter sets
    /// (excluding SEI from parameter sets), and emits 4-byte length-prefixed VCL payload.
    public static func prepareSamplePayload(
        codec: VideoCodecType,
        annexBOrRawData: Data,
        fallbackVPS: Data? = nil,
        fallbackSPS: Data? = nil,
        fallbackPPS: Data? = nil,
        width: Int? = nil,
        height: Int? = nil
    ) -> PreparedSamplePayload {
        let rawNALUs = splitAnnexBNALUnits(annexBOrRawData)
        var vps = fallbackVPS.map(strippingStartCode)
        var sps = fallbackSPS.map(strippingStartCode)
        var pps = fallbackPPS.map(strippingStartCode)
        var sampleNALUs: [Data] = []
        sampleNALUs.reserveCapacity(rawNALUs.count)
        var containsIDR = false

        switch codec {
        case .h264:
            for nalu in rawNALUs {
                guard let first = nalu.first else { continue }
                let nalType = first & 0x1F
                switch nalType {
                case 7:
                    sps = nalu
                case 8:
                    pps = nalu
                case 5:
                    containsIDR = true
                    sampleNALUs.append(nalu)
                default:
                    // Keep slices and SEI (type 6) in sample payload; never pass SEI as parameter set.
                    sampleNALUs.append(nalu)
                }
            }

        case .h265:
            for nalu in rawNALUs {
                guard nalu.count >= 2 else { continue }
                let nalType = (nalu[nalu.startIndex] >> 1) & 0x3F
                switch nalType {
                case 32:
                    vps = nalu
                case 33:
                    sps = nalu
                case 34:
                    pps = nalu
                case 16...21:
                    containsIDR = true
                    sampleNALUs.append(nalu)
                default:
                    // Keep slices and SEI (39, 40) in sample payload; never pass SEI as parameter set.
                    sampleNALUs.append(nalu)
                }
            }

        default:
            sampleNALUs = rawNALUs
        }

        let bundle = ParameterSetBundle(
            codec: codec,
            vps: codec == .h265 ? vps : nil,
            sps: sps,
            pps: pps,
            width: width,
            height: height
        )
        let lengthPrefixed = nalUnitsToLengthPrefixed(sampleNALUs)
        return PreparedSamplePayload(
            parameterSets: bundle,
            lengthPrefixedData: lengthPrefixed,
            containsIDR: containsIDR
        )
    }

    public static func isH264KeyFrame(_ nalu: Data) -> Bool {
        guard let first = nalu.first else { return false }
        return (first & 0x1F) == 5
    }

    public static func isH265KeyFrame(_ nalu: Data) -> Bool {
        guard nalu.count >= 2 else { return false }
        let nalType = (nalu[nalu.startIndex] >> 1) & 0x3F
        return (16...21).contains(nalType)
    }

    // MARK: - CoreMedia Format Description & Sample Buffer Builders

    /// Builds a `CMVideoFormatDescription` with separate parameter sets:
    /// - H.264: `[SPS, PPS]` via `CMVideoFormatDescriptionCreateFromH264ParameterSets`
    /// - H.265: `[VPS, SPS, PPS]` separately via `CMVideoFormatDescriptionCreateFromHEVCParameterSets`
    public static func makeFormatDescription(from bundle: ParameterSetBundle) throws -> CMVideoFormatDescription {
        switch bundle.codec {
        case .h264:
            guard let rawSPS = bundle.sps, !rawSPS.isEmpty,
                  let rawPPS = bundle.pps, !rawPPS.isEmpty else {
                throw NALFormatError.missingParameterSets(.h264)
            }
            let sps = strippingStartCode(rawSPS)
            let pps = strippingStartCode(rawPPS)

            var desc: CMVideoFormatDescription?
            let status: OSStatus = sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return kCMFormatDescriptionError_InvalidParameter
                    }
                    let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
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
            guard status == noErr, let formatDescription = desc else {
                throw NALFormatError.formatDescriptionFailed(status)
            }
            return formatDescription

        case .h265:
            guard let rawVPS = bundle.vps, !rawVPS.isEmpty,
                  let rawSPS = bundle.sps, !rawSPS.isEmpty,
                  let rawPPS = bundle.pps, !rawPPS.isEmpty else {
                throw NALFormatError.missingParameterSets(.h265)
            }
            let vps = strippingStartCode(rawVPS)
            let sps = strippingStartCode(rawSPS)
            let pps = strippingStartCode(rawPPS)

            var desc: CMVideoFormatDescription?
            let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
                sps.withUnsafeBytes { spsRaw in
                    pps.withUnsafeBytes { ppsRaw in
                        guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                            return kCMFormatDescriptionError_InvalidParameter
                        }
                        let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: pointers,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &desc
                        )
                    }
                }
            }
            guard status == noErr, let formatDescription = desc else {
                throw NALFormatError.formatDescriptionFailed(status)
            }
            return formatDescription

        default:
            throw NALFormatError.unsupportedCodec(bundle.codec)
        }
    }

    /// Creates a `CMSampleBuffer` wrapping 4-byte length-prefixed AVCC/HVCC video data.
    public static func makeSampleBuffer(
        lengthPrefixedData: Data,
        formatDescription: CMVideoFormatDescription,
        pts: TimeInterval,
        dts: TimeInterval? = nil,
        isSync: Bool
    ) throws -> CMSampleBuffer {
        guard !lengthPrefixedData.isEmpty else {
            throw NALFormatError.emptyPayload
        }

        var blockBuffer: CMBlockBuffer?
        let createBlockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: lengthPrefixedData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: lengthPrefixedData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createBlockStatus == kCMBlockBufferNoErr, let block = blockBuffer else {
            throw NALFormatError.blockBufferFailed(createBlockStatus)
        }

        let assureStatus = CMBlockBufferAssureBlockMemory(block)
        guard assureStatus == kCMBlockBufferNoErr else {
            throw NALFormatError.blockBufferFailed(assureStatus)
        }

        let replaceStatus = lengthPrefixedData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: lengthPrefixedData.count
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            throw NALFormatError.blockBufferFailed(replaceStatus)
        }

        let ptsTime = CMTime(seconds: max(0, pts), preferredTimescale: 90_000)
        let dtsTime = dts.map { CMTime(seconds: max(0, $0), preferredTimescale: 90_000) } ?? .invalid
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: ptsTime,
            decodeTimeStamp: dtsTime
        )
        var sampleSize = lengthPrefixedData.count
        var sampleBuffer: CMSampleBuffer?

        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let buffer = sampleBuffer else {
            throw NALFormatError.sampleBufferFailed(sampleStatus)
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let rawDict = CFArrayGetValueAtIndex(attachments, 0) {
            let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
            let notSyncValue: CFBoolean = isSync ? kCFBooleanFalse : kCFBooleanTrue
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(notSyncValue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                Unmanaged.passUnretained(notSyncValue).toOpaque()
            )
        }

        return buffer
    }

    // MARK: - Private

    private static func annexBStartCodeLength(base: UnsafePointer<UInt8>, index: Int, count: Int) -> Int {
        if index + 3 < count,
           base[index] == 0x00, base[index + 1] == 0x00, base[index + 2] == 0x00, base[index + 3] == 0x01 {
            return 4
        }
        if index + 2 < count,
           base[index] == 0x00, base[index + 1] == 0x00, base[index + 2] == 0x01 {
            return 3
        }
        return 0
    }
}
