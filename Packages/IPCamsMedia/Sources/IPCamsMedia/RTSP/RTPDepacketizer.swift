import Foundation
import os

/// Parsed RFC 3550 RTP packet header.
public struct RTPHeader: Sendable, Equatable {
    public let version: UInt8
    public let padding: Bool
    public let hasExtension: Bool
    public let csrcCount: UInt8
    public let marker: Bool
    public let payloadType: UInt8
    public let sequenceNumber: UInt16
    public let timestamp: UInt32
    public let ssrc: UInt32
    public let payloadRange: Range<Int>

    public static func parse(from packet: Data) -> RTPHeader? {
        guard packet.count >= 12 else { return nil }
        return packet.withUnsafeBytes { raw -> RTPHeader? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let b0 = base[0]
            let b1 = base[1]
            let version = (b0 >> 6) & 0x03
            guard version == 2 else { return nil }

            let padding = (b0 & 0x20) != 0
            let hasExtension = (b0 & 0x10) != 0
            let csrcCount = b0 & 0x0F
            let marker = (b1 & 0x80) != 0
            let payloadType = b1 & 0x7F
            let seq = (UInt16(base[2]) << 8) | UInt16(base[3])
            let ts = (UInt32(base[4]) << 24)
                | (UInt32(base[5]) << 16)
                | (UInt32(base[6]) << 8)
                | UInt32(base[7])
            let ssrc = (UInt32(base[8]) << 24)
                | (UInt32(base[9]) << 16)
                | (UInt32(base[10]) << 8)
                | UInt32(base[11])

            var offset = 12 + Int(csrcCount) * 4
            guard offset <= packet.count else { return nil }

            if hasExtension {
                guard offset + 4 <= packet.count else { return nil }
                let extWords = (Int(base[offset + 2]) << 8) | Int(base[offset + 3])
                offset += 4 + extWords * 4
                guard offset <= packet.count else { return nil }
            }

            var end = packet.count
            if padding {
                guard end > offset else { return nil }
                let padLen = Int(base[end - 1])
                guard padLen > 0, end - padLen >= offset else { return nil }
                end -= padLen
            }

            return RTPHeader(
                version: version,
                padding: padding,
                hasExtension: hasExtension,
                csrcCount: csrcCount,
                marker: marker,
                payloadType: payloadType,
                sequenceNumber: seq,
                timestamp: ts,
                ssrc: ssrc,
                payloadRange: offset..<end
            )
        }
    }
}

/// Pure-Swift RTP depacketizer supporting:
/// - RFC 6184 H.264 (Single NAL, STAP-A, FU-A)
/// - RFC 7798 H.265 (Single NAL, AP, FU)
/// - RFC 3640 AAC (`mpeg4-generic` AU-headers)
/// - G.711 PCMU / PCMA and Opus
/// - ONVIF RTP XML metadata (`application/vnd.onvif.metadata`)
public final class RTPDepacketizer: @unchecked Sendable {
    private static let annexBStartCode = Data([0x00, 0x00, 0x00, 0x01])

    private let lock = OSAllocatedUnfairLock()
    private var streamEpoch: UInt64

    // Track state per RTP payload type or explicit track binding
    private var videoTrack: SDPTrack?
    private var audioTrack: SDPTrack?
    private var metadataTrack: SDPTrack?

    // Cached parameter sets (from SDP and/or in-band)
    private var cachedVPS: Data?
    private var cachedSPS: Data?
    private var cachedPPS: Data?

    // Video access unit assembly state
    private var currentVideoRTPTimestamp: UInt32?
    private var pendingVideoNALUs: [Data] = []
    private var pendingVideoHasIDR = false
    private var fuBuffer = Data()
    private var fuActive = false
    private var fuLastSeq: UInt16 = 0
    private var fuTimestamp: UInt32 = 0
    private var baseVideoRTPTimestamp: UInt32?

    // Audio timestamp state
    private var baseAudioRTPTimestamp: UInt32?

    // ONVIF metadata assembly buffer
    private var metadataBuffer = Data()
    private var baseMetadataRTPTimestamp: UInt32?

    public var onVideoPacket: (@Sendable (EncodedMediaPacket) -> Void)?
    public var onAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    public var onONVIFMetadata: (@Sendable (Data, TimeInterval) -> Void)?

    public init(
        streamEpoch: UInt64 = 1,
        videoTrack: SDPTrack? = nil,
        audioTrack: SDPTrack? = nil,
        metadataTrack: SDPTrack? = nil
    ) {
        self.streamEpoch = streamEpoch
        self.videoTrack = videoTrack
        self.audioTrack = audioTrack
        self.metadataTrack = metadataTrack
        self.cachedVPS = videoTrack?.spropVPS
        self.cachedSPS = videoTrack?.spropSPS
        self.cachedPPS = videoTrack?.spropPPS
    }

    public func configure(
        streamEpoch: UInt64,
        session: SDPSessionDescription
    ) {
        lock.lock()
        defer { lock.unlock() }
        self.streamEpoch = streamEpoch
        self.videoTrack = session.videoTrack
        self.audioTrack = session.audioTrack
        self.metadataTrack = session.metadataTrack
        self.cachedVPS = session.videoTrack?.spropVPS
        self.cachedSPS = session.videoTrack?.spropSPS
        self.cachedPPS = session.videoTrack?.spropPPS
        resetAssemblyLocked()
    }

    public func reset(streamEpoch: UInt64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let streamEpoch {
            self.streamEpoch = streamEpoch
        }
        resetAssemblyLocked()
    }

    private func resetAssemblyLocked() {
        currentVideoRTPTimestamp = nil
        pendingVideoNALUs.removeAll(keepingCapacity: true)
        pendingVideoHasIDR = false
        fuBuffer.removeAll(keepingCapacity: true)
        fuActive = false
        fuLastSeq = 0
        fuTimestamp = 0
        baseVideoRTPTimestamp = nil
        baseAudioRTPTimestamp = nil
        metadataBuffer.removeAll(keepingCapacity: true)
        baseMetadataRTPTimestamp = nil
    }

    /// Feeds a raw RTP packet (header + payload) into the appropriate track depacketizer.
    public func ingestRTPPacket(_ packet: Data, trackHint: SDPMediaKind? = nil) {
        guard let header = RTPHeader.parse(from: packet) else { return }
        let payload = packet.subdata(in: header.payloadRange)

        lock.lock()
        let resolvedKind = resolveMediaKindLocked(payloadType: Int(header.payloadType), hint: trackHint)
        switch resolvedKind {
        case .video:
            let packets = ingestVideoLocked(header: header, payload: payload)
            let callback = onVideoPacket
            lock.unlock()
            for pkt in packets {
                callback?(pkt)
            }
        case .audio:
            let packets = ingestAudioLocked(header: header, payload: payload)
            let callback = onAudioPacket
            lock.unlock()
            for pkt in packets {
                callback?(pkt)
            }
        case .application:
            let emitted = ingestMetadataLocked(header: header, payload: payload)
            let callback = onONVIFMetadata
            lock.unlock()
            if let emitted {
                callback?(emitted.0, emitted.1)
            }
        case .unknown:
            lock.unlock()
        }
    }

    private func resolveMediaKindLocked(payloadType: Int, hint: SDPMediaKind?) -> SDPMediaKind {
        if let hint {
            return hint
        }
        if let videoTrack, videoTrack.payloadType == payloadType {
            return .video
        }
        if let audioTrack, audioTrack.payloadType == payloadType {
            return .audio
        }
        if let metadataTrack, metadataTrack.payloadType == payloadType {
            return .application
        }
        if payloadType == 0 || payloadType == 8 {
            return .audio
        }
        return .video
    }

    // MARK: - Video (H.264 / H.265 / AV1)

    private func ingestVideoLocked(header: RTPHeader, payload: Data) -> [EncodedMediaPacket] {
        guard let track = videoTrack else { return [] }
        let codec = track.videoCodec ?? .unknown
        guard !payload.isEmpty else { return [] }

        var emitted: [EncodedMediaPacket] = []

        // If timestamp advanced before previous AU saw marker bit, flush previous AU.
        if let activeTS = currentVideoRTPTimestamp, activeTS != header.timestamp, !pendingVideoNALUs.isEmpty {
            if let flushed = flushPendingVideoAccessUnitLocked(rtpTimestamp: activeTS, track: track) {
                emitted.append(flushed)
            }
        }
        currentVideoRTPTimestamp = header.timestamp

        switch codec {
        case .h264:
            depacketizeH264Locked(header: header, payload: payload)
        case .h265:
            depacketizeH265Locked(header: header, payload: payload)
        case .av1:
            // Raw OBU stream passthrough
            pendingVideoNALUs.append(payload)
            pendingVideoHasIDR = true
        case .mjpeg:
            pendingVideoNALUs.append(payload)
            pendingVideoHasIDR = true
        case .unknown:
            return []
        }

        if header.marker, !pendingVideoNALUs.isEmpty {
            if let flushed = flushPendingVideoAccessUnitLocked(rtpTimestamp: header.timestamp, track: track) {
                emitted.append(flushed)
            }
        }

        return emitted
    }

    private func depacketizeH264Locked(header: RTPHeader, payload: Data) {
        let firstByte = payload[payload.startIndex]
        let nalType = firstByte & 0x1F

        switch nalType {
        case 1...23:
            // Single NAL unit
            fuActive = false
            appendH264NALULocked(payload)

        case 24:
            // STAP-A (RFC 6184 Section 5.7.1)
            fuActive = false
            var offset = payload.startIndex + 1
            while offset + 2 <= payload.endIndex {
                let len = (Int(payload[offset]) << 8) | Int(payload[offset + 1])
                offset += 2
                guard len > 0, offset + len <= payload.endIndex else { break }
                let nalu = payload.subdata(in: offset..<(offset + len))
                appendH264NALULocked(nalu)
                offset += len
            }

        case 28:
            // FU-A (RFC 6184 Section 5.8)
            guard payload.count >= 2 else { return }
            let fuIndicator = payload[payload.startIndex]
            let fuHeader = payload[payload.startIndex + 1]
            let startBit = (fuHeader & 0x80) != 0
            let endBit = (fuHeader & 0x40) != 0
            let reconstructedType = fuHeader & 0x1F
            let fragment = payload.subdata(in: (payload.startIndex + 2)..<payload.endIndex)

            if startBit {
                fuBuffer.removeAll(keepingCapacity: true)
                let nalHeader = (fuIndicator & 0xE0) | reconstructedType
                fuBuffer.append(nalHeader)
                fuBuffer.append(fragment)
                fuActive = true
                fuLastSeq = header.sequenceNumber
                fuTimestamp = header.timestamp
            } else if fuActive && fuTimestamp == header.timestamp && (header.sequenceNumber == fuLastSeq &+ 1) {
                fuBuffer.append(fragment)
                fuLastSeq = header.sequenceNumber
            } else {
                // Packet loss in FU-A stream: discard partial NALU
                fuActive = false
                fuBuffer.removeAll(keepingCapacity: true)
                return
            }

            if endBit && fuActive {
                let assembled = fuBuffer
                fuActive = false
                fuBuffer.removeAll(keepingCapacity: true)
                appendH264NALULocked(assembled)
            }

        default:
            break
        }
    }

    private func appendH264NALULocked(_ nalu: Data) {
        guard !nalu.isEmpty else { return }
        let nalType = nalu[nalu.startIndex] & 0x1F
        if nalType == 7 {
            cachedSPS = nalu
        } else if nalType == 8 {
            cachedPPS = nalu
        } else if nalType == 5 {
            pendingVideoHasIDR = true
        }
        pendingVideoNALUs.append(nalu)
    }

    private func depacketizeH265Locked(header: RTPHeader, payload: Data) {
        guard payload.count >= 2 else { return }
        let b0 = payload[payload.startIndex]
        let b1 = payload[payload.startIndex + 1]
        let nalType = (b0 >> 1) & 0x3F

        switch nalType {
        case 0...47:
            // Single NAL unit
            fuActive = false
            appendH265NALULocked(payload)

        case 48:
            // Aggregation Packet (AP, RFC 7798 Section 4.4.2)
            fuActive = false
            var offset = payload.startIndex + 2
            while offset + 2 <= payload.endIndex {
                let len = (Int(payload[offset]) << 8) | Int(payload[offset + 1])
                offset += 2
                guard len > 0, offset + len <= payload.endIndex else { break }
                let nalu = payload.subdata(in: offset..<(offset + len))
                appendH265NALULocked(nalu)
                offset += len
            }

        case 49:
            // Fragmentation Unit (FU, RFC 7798 Section 4.4.3)
            guard payload.count >= 3 else { return }
            let fuHeader = payload[payload.startIndex + 2]
            let startBit = (fuHeader & 0x80) != 0
            let endBit = (fuHeader & 0x40) != 0
            let fuType = fuHeader & 0x3F
            let fragment = payload.subdata(in: (payload.startIndex + 3)..<payload.endIndex)

            if startBit {
                fuBuffer.removeAll(keepingCapacity: true)
                let reconstructedB0 = (b0 & 0x81) | (fuType << 1)
                fuBuffer.append(reconstructedB0)
                fuBuffer.append(b1)
                fuBuffer.append(fragment)
                fuActive = true
                fuLastSeq = header.sequenceNumber
                fuTimestamp = header.timestamp
            } else if fuActive && fuTimestamp == header.timestamp && (header.sequenceNumber == fuLastSeq &+ 1) {
                fuBuffer.append(fragment)
                fuLastSeq = header.sequenceNumber
            } else {
                fuActive = false
                fuBuffer.removeAll(keepingCapacity: true)
                return
            }

            if endBit && fuActive {
                let assembled = fuBuffer
                fuActive = false
                fuBuffer.removeAll(keepingCapacity: true)
                appendH265NALULocked(assembled)
            }

        default:
            break
        }
    }

    private func appendH265NALULocked(_ nalu: Data) {
        guard nalu.count >= 2 else { return }
        let nalType = (nalu[nalu.startIndex] >> 1) & 0x3F
        if nalType == 32 {
            cachedVPS = nalu
        } else if nalType == 33 {
            cachedSPS = nalu
        } else if nalType == 34 {
            cachedPPS = nalu
        } else if (16...21).contains(nalType) {
            pendingVideoHasIDR = true
        }
        pendingVideoNALUs.append(nalu)
    }

    private func flushPendingVideoAccessUnitLocked(rtpTimestamp: UInt32, track: SDPTrack) -> EncodedMediaPacket? {
        guard !pendingVideoNALUs.isEmpty else { return nil }
        let codec = track.videoCodec ?? .unknown

        var annexB = Data()
        if codec == .h264 || codec == .h265 {
            var totalCapacity = 0
            for nalu in pendingVideoNALUs {
                totalCapacity += 4 + nalu.count
            }
            annexB.reserveCapacity(totalCapacity)
            for nalu in pendingVideoNALUs {
                annexB.append(Self.annexBStartCode)
                annexB.append(nalu)
            }
        } else {
            for nalu in pendingVideoNALUs {
                annexB.append(nalu)
            }
        }

        let isKeyFrame = pendingVideoHasIDR
        pendingVideoNALUs.removeAll(keepingCapacity: true)
        pendingVideoHasIDR = false

        let pts = computePTS(rtpTimestamp: rtpTimestamp, clockRate: max(1, track.clockRate), base: &baseVideoRTPTimestamp)

        return EncodedMediaPacket(
            streamEpoch: streamEpoch,
            codec: codec,
            pts: pts,
            dts: nil,
            isKeyFrame: isKeyFrame,
            data: annexB,
            vps: codec == .h265 ? cachedVPS : nil,
            sps: (codec == .h264 || codec == .h265) ? cachedSPS : nil,
            pps: (codec == .h264 || codec == .h265) ? cachedPPS : nil,
            width: track.width,
            height: track.height
        )
    }

    // MARK: - Audio (RFC 3640 AAC, Opus, G.711)

    private func ingestAudioLocked(header: RTPHeader, payload: Data) -> [EncodedAudioPacket] {
        guard !payload.isEmpty else { return [] }

        let codec: AudioCodecType
        let clockRate: Int
        let channels: Int
        let sizeLen: Int
        let indexLen: Int
        let configData: Data?

        if let track = audioTrack {
            codec = track.audioCodec ?? .unknown
            clockRate = max(1, track.clockRate)
            channels = max(1, track.channelCount)
            sizeLen = track.aacSizeLength
            indexLen = track.aacIndexLength
            configData = track.aacConfig
        } else if header.payloadType == 0 {
            codec = .g711uLaw
            clockRate = 8000
            channels = 1
            sizeLen = 13
            indexLen = 3
            configData = nil
        } else if header.payloadType == 8 {
            codec = .g711aLaw
            clockRate = 8000
            channels = 1
            sizeLen = 13
            indexLen = 3
            configData = nil
        } else {
            return []
        }

        let basePTS = computePTS(rtpTimestamp: header.timestamp, clockRate: clockRate, base: &baseAudioRTPTimestamp)

        switch codec {
        case .aac:
            return depacketizeRFC3640AAC(
                payload: payload,
                basePTS: basePTS,
                sampleRate: Double(clockRate),
                channels: channels,
                sizeLength: sizeLen,
                indexLength: indexLen,
                configData: configData
            )

        case .g711uLaw, .g711aLaw, .opus, .pcm:
            return [
                EncodedAudioPacket(
                    streamEpoch: streamEpoch,
                    codec: codec,
                    pts: basePTS,
                    sampleRate: Double(clockRate),
                    channelCount: channels,
                    data: payload,
                    configData: configData
                )
            ]

        case .unknown:
            return []
        }
    }

    private func depacketizeRFC3640AAC(
        payload: Data,
        basePTS: TimeInterval,
        sampleRate: Double,
        channels: Int,
        sizeLength: Int,
        indexLength: Int,
        configData: Data?
    ) -> [EncodedAudioPacket] {
        // RFC 3640 Section 3.2.1: 2-byte AU-headers-length (in bits)
        guard payload.count >= 2 else { return [] }
        let auHeadersLengthBits = (Int(payload[payload.startIndex]) << 8) | Int(payload[payload.startIndex + 1])
        let auHeaderBytes = (auHeadersLengthBits + 7) / 8
        let auDataStart = payload.startIndex + 2 + auHeaderBytes
        guard auDataStart <= payload.endIndex else { return [] }

        let headerSlice = payload.subdata(in: (payload.startIndex + 2)..<auDataStart)
        let entryBits = max(1, sizeLength + indexLength)
        let auCount = auHeadersLengthBits / entryBits

        var reader = BitReader(data: headerSlice)
        var auSizes: [Int] = []
        auSizes.reserveCapacity(auCount)
        for i in 0..<auCount {
            guard let size = reader.readBits(sizeLength) else { break }
            // First AU uses indexLength, subsequent may use indexDeltaLength; both default to 3 bits in AAC-hbr
            _ = reader.readBits(i == 0 ? indexLength : indexLength)
            auSizes.append(size)
        }

        var packets: [EncodedAudioPacket] = []
        var offset = auDataStart
        let frameDuration = 1024.0 / max(8000.0, sampleRate)

        for (idx, size) in auSizes.enumerated() {
            guard size > 0, offset + size <= payload.endIndex else { break }
            let frameData = payload.subdata(in: offset..<(offset + size))
            offset += size
            packets.append(
                EncodedAudioPacket(
                    streamEpoch: streamEpoch,
                    codec: .aac,
                    pts: basePTS + Double(idx) * frameDuration,
                    sampleRate: sampleRate,
                    channelCount: channels,
                    data: frameData,
                    configData: configData
                )
            )
        }
        return packets
    }

    // MARK: - ONVIF XML Metadata

    private func ingestMetadataLocked(header: RTPHeader, payload: Data) -> (Data, TimeInterval)? {
        guard !payload.isEmpty else { return nil }
        metadataBuffer.append(payload)

        let clockRate = max(1, metadataTrack?.clockRate ?? 90000)
        let pts = computePTS(rtpTimestamp: header.timestamp, clockRate: clockRate, base: &baseMetadataRTPTimestamp)

        if header.marker {
            let xml = metadataBuffer
            metadataBuffer.removeAll(keepingCapacity: true)
            return (xml, pts)
        }
        return nil
    }

    // MARK: - Helpers

    private func computePTS(rtpTimestamp: UInt32, clockRate: Int, base: inout UInt32?) -> TimeInterval {
        if base == nil {
            base = rtpTimestamp
        }
        let delta = rtpTimestamp &- (base ?? rtpTimestamp)
        return Double(delta) / Double(clockRate)
    }
}

private struct BitReader {
    let data: Data
    var bitOffset: Int = 0

    mutating func readBits(_ count: Int) -> Int? {
        guard count >= 0, bitOffset + count <= data.count * 8 else { return nil }
        var value = 0
        for _ in 0..<count {
            let byteIndex = data.startIndex + (bitOffset / 8)
            let bitInByte = 7 - (bitOffset % 8)
            let bit = Int((data[byteIndex] >> bitInByte) & 0x01)
            value = (value << 1) | bit
            bitOffset += 1
        }
        return value
    }
}
