import Foundation
import XCTest
@testable import IPCamsMedia

final class SDPAndRTPTests: XCTestCase {
    func testParseSDPWithH264AACAndONVIFMetadata() {
        let sdp = """
        v=0\r
        o=- 123456 1 IN IP4 192.168.1.50\r
        s=IPCams Live Stream\r
        c=IN IP4 192.168.1.50\r
        a=control:*\r
        m=video 0 RTP/AVP 96\r
        a=rtpmap:96 H264/90000\r
        a=fmtp:96 packetization-mode=1; sprop-parameter-sets=Z0LgHvQFAeyA,aM48gA==; profile-level-id=42E01E\r
        a=framesize:96 1920-1080\r
        a=framerate:25.0\r
        a=control:trackID=1\r
        m=audio 0 RTP/AVP 97\r
        a=rtpmap:97 mpeg4-generic/16000/1\r
        a=fmtp:97 streamtype=5; profile-level-id=1; mode=AAC-hbr; sizelength=13; indexlength=3; indexdeltalength=3; config=1408\r
        a=control:trackID=2\r
        m=application 0 RTP/AVP 107\r
        a=rtpmap:107 vnd.onvif.metadata/90000\r
        a=control:trackID=3\r
        """

        let session = SDPParser.parse(sdp)
        XCTAssertEqual(session.sessionName, "IPCams Live Stream")
        XCTAssertEqual(session.tracks.count, 3)

        let video = session.videoTrack
        XCTAssertNotNil(video)
        XCTAssertEqual(video?.videoCodec, .h264)
        XCTAssertEqual(video?.payloadType, 96)
        XCTAssertEqual(video?.clockRate, 90000)
        XCTAssertEqual(video?.width, 1920)
        XCTAssertEqual(video?.height, 1080)
        XCTAssertEqual(video?.frameRate, 25.0)
        XCTAssertEqual(video?.controlURI, "trackID=1")
        XCTAssertNotNil(video?.spropSPS)
        XCTAssertNotNil(video?.spropPPS)

        let audio = session.audioTrack
        XCTAssertNotNil(audio)
        XCTAssertEqual(audio?.audioCodec, .aac)
        XCTAssertEqual(audio?.clockRate, 16000)
        XCTAssertEqual(audio?.channelCount, 1)
        XCTAssertEqual(audio?.aacConfig, Data([0x14, 0x08]))
        XCTAssertEqual(audio?.aacSizeLength, 13)

        let metadata = session.metadataTrack
        XCTAssertNotNil(metadata)
        XCTAssertTrue(metadata?.isONVIFMetadata == true)
        XCTAssertEqual(metadata?.controlURI, "trackID=3")
    }

    func testParseSDPWithH265SpropParameterSets() {
        let vpsBytes = Data([0x40, 0x01, 0x0C, 0x01])
        let spsBytes = Data([0x42, 0x01, 0x01, 0x01])
        let ppsBytes = Data([0x44, 0x01, 0xC1, 0x72])

        let sdp = """
        v=0
        s=HEVC Camera
        m=video 0 RTP/AVP 96
        a=rtpmap:96 H265/90000
        a=fmtp:96 sprop-vps=\(vpsBytes.base64EncodedString()); sprop-sps=\(spsBytes.base64EncodedString()); sprop-pps=\(ppsBytes.base64EncodedString())
        a=control:video
        """

        let session = SDPParser.parse(sdp)
        let video = session.videoTrack
        XCTAssertEqual(video?.videoCodec, .h265)
        XCTAssertEqual(video?.spropVPS, vpsBytes)
        XCTAssertEqual(video?.spropSPS, spsBytes)
        XCTAssertEqual(video?.spropPPS, ppsBytes)
    }

    func testH264STAPAAndFUADepacketization() {
        let sdp = """
        m=video 0 RTP/AVP 96
        a=rtpmap:96 H264/90000
        """
        let session = SDPParser.parse(sdp)
        let depacketizer = RTPDepacketizer()
        depacketizer.configure(streamEpoch: 7, session: session)

        var received: [EncodedMediaPacket] = []
        depacketizer.onVideoPacket = { packet in
            received.append(packet)
        }

        // 1. STAP-A (type 24) containing SPS (type 7) and PPS (type 8)
        let sps = Data([0x67, 0x42, 0xE0, 0x1E])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        var stapPayload = Data([0x78]) // F=0, NRI=3, Type=24 (STAP-A)
        stapPayload.append(contentsOf: [0x00, UInt8(sps.count)])
        stapPayload.append(sps)
        stapPayload.append(contentsOf: [0x00, UInt8(pps.count)])
        stapPayload.append(pps)

        let stapRTP = makeRTPPacket(payloadType: 96, sequence: 1, timestamp: 9000, marker: false, payload: stapPayload)
        depacketizer.ingestRTPPacket(stapRTP, trackHint: .video)

        // 2. FU-A (type 28) fragmented IDR (type 5) across 2 packets
        let idrBodyPart1 = Data([0x11, 0x22, 0x33])
        let idrBodyPart2 = Data([0x44, 0x55, 0x66])

        var fua1 = Data([0x7C, 0x85]) // FU indicator (NRI=3, Type=28), FU header (S=1, E=0, Type=5)
        fua1.append(idrBodyPart1)
        var fua2 = Data([0x7C, 0x45]) // FU indicator (NRI=3, Type=28), FU header (S=0, E=1, Type=5)
        fua2.append(idrBodyPart2)

        depacketizer.ingestRTPPacket(
            makeRTPPacket(payloadType: 96, sequence: 2, timestamp: 9000, marker: false, payload: fua1),
            trackHint: .video
        )
        depacketizer.ingestRTPPacket(
            makeRTPPacket(payloadType: 96, sequence: 3, timestamp: 9000, marker: true, payload: fua2),
            trackHint: .video
        )

        XCTAssertEqual(received.count, 1)
        let packet = received[0]
        XCTAssertEqual(packet.streamEpoch, 7)
        XCTAssertEqual(packet.codec, .h264)
        XCTAssertTrue(packet.isKeyFrame)
        XCTAssertEqual(packet.sps, sps)
        XCTAssertEqual(packet.pps, pps)

        let nalUnits = NALFormatConverter.splitAnnexBNALUnits(packet.data)
        XCTAssertEqual(nalUnits.count, 3)
        XCTAssertEqual(nalUnits[0], sps)
        XCTAssertEqual(nalUnits[1], pps)
        XCTAssertEqual(nalUnits[2], Data([0x65, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]))
    }

    func testH265FUDepacketizationAndONVIFMetadata() {
        let sdp = """
        m=video 0 RTP/AVP 96
        a=rtpmap:96 H265/90000
        m=application 0 RTP/AVP 107
        a=rtpmap:107 vnd.onvif.metadata/90000
        """
        let session = SDPParser.parse(sdp)
        let depacketizer = RTPDepacketizer()
        depacketizer.configure(streamEpoch: 3, session: session)

        var videoPackets: [EncodedMediaPacket] = []
        var metadataPayloads: [Data] = []
        depacketizer.onVideoPacket = { videoPackets.append($0) }
        depacketizer.onONVIFMetadata = { data, _ in metadataPayloads.append(data) }

        // H.265 FU (NAL type 49): PayloadHdr (0x62, 0x01 -> type 49), FU header (S=1, E=0, FuType=19 IDR_W_RADL)
        let fu1 = Data([0x62, 0x01, UInt8(0x80 | 19), 0xAA, 0xBB])
        let fu2 = Data([0x62, 0x01, UInt8(0x40 | 19), 0xCC, 0xDD])

        depacketizer.ingestRTPPacket(makeRTPPacket(payloadType: 96, sequence: 10, timestamp: 18000, marker: false, payload: fu1))
        depacketizer.ingestRTPPacket(makeRTPPacket(payloadType: 96, sequence: 11, timestamp: 18000, marker: true, payload: fu2))

        XCTAssertEqual(videoPackets.count, 1)
        XCTAssertTrue(videoPackets[0].isKeyFrame)
        let nalus = NALFormatConverter.splitAnnexBNALUnits(videoPackets[0].data)
        XCTAssertEqual(nalus.count, 1)
        // Reconstructed H.265 header: ((0x62 & 0x81) | (19 << 1)) = 0x26, 0x01
        XCTAssertEqual(nalus[0], Data([0x26, 0x01, 0xAA, 0xBB, 0xCC, 0xDD]))

        // ONVIF XML metadata split across 2 RTP packets
        let xmlPart1 = Data("<tt:MetadataStream>".utf8)
        let xmlPart2 = Data("<tt:Event>Motion</tt:Event></tt:MetadataStream>".utf8)
        depacketizer.ingestRTPPacket(makeRTPPacket(payloadType: 107, sequence: 1, timestamp: 5000, marker: false, payload: xmlPart1))
        depacketizer.ingestRTPPacket(makeRTPPacket(payloadType: 107, sequence: 2, timestamp: 5000, marker: true, payload: xmlPart2))

        XCTAssertEqual(metadataPayloads.count, 1)
        XCTAssertEqual(String(data: metadataPayloads[0], encoding: .utf8), "<tt:MetadataStream><tt:Event>Motion</tt:Event></tt:MetadataStream>")
    }

    // MARK: - Helper

    private func makeRTPPacket(
        payloadType: UInt8,
        sequence: UInt16,
        timestamp: UInt32,
        marker: Bool,
        payload: Data
    ) -> Data {
        var data = Data(capacity: 12 + payload.count)
        data.append(0x80) // V=2, P=0, X=0, CC=0
        data.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
        data.append(UInt8((sequence >> 8) & 0xFF))
        data.append(UInt8(sequence & 0xFF))
        data.append(UInt8((timestamp >> 24) & 0xFF))
        data.append(UInt8((timestamp >> 16) & 0xFF))
        data.append(UInt8((timestamp >> 8) & 0xFF))
        data.append(UInt8(timestamp & 0xFF))
        data.append(contentsOf: [0x12, 0x34, 0x56, 0x78]) // SSRC
        data.append(payload)
        return data
    }
}
