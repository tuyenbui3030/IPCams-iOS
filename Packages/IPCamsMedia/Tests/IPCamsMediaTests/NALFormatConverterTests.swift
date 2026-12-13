import CoreMedia
import Foundation
import XCTest
@testable import IPCamsMedia

final class NALFormatConverterTests: XCTestCase {
    func testAnnexBToLengthPrefixedRoundTripWithMixedStartCodes() {
        let nalu1 = Data([0x67, 0x42, 0xE0, 0x1E])
        let nalu2 = Data([0x68, 0xCE, 0x3C, 0x80])
        let nalu3 = Data([0x65, 0x88, 0x84, 0x21, 0x00, 0x01])

        // Mix 4-byte and 3-byte Annex-B start codes
        var annexB = Data()
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(nalu1)
        annexB.append(contentsOf: [0x00, 0x00, 0x01])
        annexB.append(nalu2)
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(nalu3)

        let avcc = NALFormatConverter.annexBToLengthPrefixed(annexB)
        let extracted = NALFormatConverter.splitLengthPrefixedNALUnits(avcc)
        XCTAssertEqual(extracted, [nalu1, nalu2, nalu3])

        // Check big-endian 4-byte length prefix of first NALU
        XCTAssertEqual(Array(avcc.prefix(4)), [0x00, 0x00, 0x00, 0x04])

        let roundTrippedAnnexB = NALFormatConverter.lengthPrefixedToAnnexB(avcc)
        XCTAssertEqual(NALFormatConverter.splitAnnexBNALUnits(roundTrippedAnnexB), [nalu1, nalu2, nalu3])
    }

    func testH264ParameterSetExtractionAndFormatDescription() throws {
        // Valid 640x480 Baseline SPS and minimal PPS
        let sps = Data([0x67, 0x42, 0xE0, 0x1E, 0xF4, 0x05, 0x01, 0xEC, 0x80])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let sei = Data([0x06, 0x05, 0x02, 0xAA, 0xBB])
        let idr = Data([0x65, 0x88, 0x84, 0x21])

        var stream = Data()
        for nalu in [sps, pps, sei, idr] {
            stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            stream.append(nalu)
        }

        let prepared = NALFormatConverter.prepareSamplePayload(codec: .h264, annexBOrRawData: stream)
        XCTAssertEqual(prepared.parameterSets.sps, sps)
        XCTAssertEqual(prepared.parameterSets.pps, pps)
        XCTAssertNil(prepared.parameterSets.vps)
        XCTAssertTrue(prepared.containsIDR)
        XCTAssertTrue(prepared.parameterSets.isCompleteForFormatDescription)

        // Parameter sets should be stripped from sample payload, leaving SEI + IDR
        let sampleNALs = NALFormatConverter.splitLengthPrefixedNALUnits(prepared.lengthPrefixedData)
        XCTAssertEqual(sampleNALs, [sei, idr])

        let formatDesc = try NALFormatConverter.makeFormatDescription(from: prepared.parameterSets)
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        XCTAssertEqual(dims.width, 640)
        XCTAssertEqual(dims.height, 480)

        let sampleBuffer = try NALFormatConverter.makeSampleBuffer(
            lengthPrefixedData: prepared.lengthPrefixedData,
            formatDescription: formatDesc,
            pts: 1.0,
            isSync: true
        )
        XCTAssertEqual(CMSampleBufferGetNumSamples(sampleBuffer), 1)
    }

    func testH265ParameterSetExtractionAndTrackerChangeDetection() {
        let vps = Data([0x40, 0x01, 0x0C, 0x01])
        let sps = Data([0x42, 0x01, 0x01, 0x01])
        let pps = Data([0x44, 0x01, 0xC1, 0x72])
        let sei = Data([0x4E, 0x01, 0x05, 0x99]) // SEI prefix (type 39) must NOT become parameter set
        let idr = Data([0x26, 0x01, 0xAF, 0x10]) // IDR_W_RADL (type 19)

        var stream = Data()
        for nalu in [vps, sps, pps, sei, idr] {
            stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            stream.append(nalu)
        }

        let prepared = NALFormatConverter.prepareSamplePayload(
            codec: .h265,
            annexBOrRawData: stream,
            width: 1920,
            height: 1080
        )
        XCTAssertEqual(prepared.parameterSets.vps, vps)
        XCTAssertEqual(prepared.parameterSets.sps, sps)
        XCTAssertEqual(prepared.parameterSets.pps, pps)
        XCTAssertTrue(prepared.containsIDR)

        var tracker = ParameterSetTracker()
        XCTAssertTrue(tracker.updateIfNeeded(with: prepared.parameterSets))
        XCTAssertFalse(tracker.updateIfNeeded(with: prepared.parameterSets))

        // Simulate Sub <-> Main resolution/SPS switch
        let mainBundle = ParameterSetBundle(
            codec: .h265,
            vps: vps,
            sps: Data([0x42, 0x01, 0x02, 0x02]),
            pps: pps,
            width: 3840,
            height: 2160
        )
        XCTAssertTrue(tracker.updateIfNeeded(with: mainBundle))
    }
}
