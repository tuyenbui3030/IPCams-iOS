import Foundation
import XCTest
@testable import IPCamsNetwork

final class LANScannerTests: XCTestCase {
    func testIPv4ParsingAndFormatting() {
        let parsed = IPv4Range.parseIPv4("192.168.1.64")
        XCTAssertEqual(parsed, 0xC0A8_0140)
        if let parsed {
            XCTAssertEqual(IPv4Range.formatIPv4(parsed), "192.168.1.64")
        }

        XCTAssertNil(IPv4Range.parseIPv4("256.1.1.1"))
        XCTAssertNil(IPv4Range.parseIPv4("192.168.1"))
        XCTAssertNil(IPv4Range.parseIPv4("192.168.01.1"))
        XCTAssertNil(IPv4Range.parseIPv4("not.an.ip.addr"))
    }

    func testExplicitStartEndIPv4Range() throws {
        let range = try IPv4Range(startIP: "192.168.1.10", endIP: "192.168.1.13")
        XCTAssertEqual(range.count, 4)
        XCTAssertEqual(
            range.addresses(),
            ["192.168.1.10", "192.168.1.11", "192.168.1.12", "192.168.1.13"]
        )

        XCTAssertThrowsError(try IPv4Range(startIP: "192.168.1.20", endIP: "192.168.1.10")) { error in
            XCTAssertEqual(
                error as? LANScannerError,
                .invalidRange(start: "192.168.1.20", end: "192.168.1.10")
            )
        }
    }

    func testCIDRParsingAndEnumeration() throws {
        let slash24 = try IPv4Range(cidr: "192.168.50.15/24")
        XCTAssertEqual(slash24.count, 254)
        XCTAssertEqual(slash24.startAddress, "192.168.50.1")
        XCTAssertEqual(slash24.endAddress, "192.168.50.254")

        let slash24Full = try IPv4Range(cidr: "192.168.50.0/24", includeNetworkAndBroadcast: true)
        XCTAssertEqual(slash24Full.count, 256)
        XCTAssertEqual(slash24Full.startAddress, "192.168.50.0")
        XCTAssertEqual(slash24Full.endAddress, "192.168.50.255")

        let slash30 = try IPv4Range(cidr: "10.0.0.4/30")
        XCTAssertEqual(slash30.addresses(), ["10.0.0.5", "10.0.0.6"])

        let slash32 = try IPv4Range(cidr: "10.0.0.99/32")
        XCTAssertEqual(slash32.addresses(), ["10.0.0.99"])

        XCTAssertThrowsError(try IPv4Range(cidr: "10.0.0.1/33"))
    }

    func testDefaultCameraPortsAndPortHintModel() {
        XCTAssertEqual(
            LANScanConfiguration.defaultCameraPorts,
            [80, 554, 8000, 8080, 8899, 8554, 443, 8800, 9000]
        )
        XCTAssertEqual(LANScanner.defaultHint(for: 554), .rtsp)
        XCTAssertEqual(LANScanner.defaultHint(for: 8554), .rtsp)
        XCTAssertEqual(LANScanner.defaultHint(for: 8899), .onvif)
        XCTAssertEqual(LANScanner.defaultHint(for: 443), .https)
        XCTAssertEqual(LANScanner.defaultHint(for: 9000), .proprietary)
    }

    func testHTTPAndRTSPBannerFingerprinting() {
        let httpBanner = """
        HTTP/1.1 401 Unauthorized\r\n\
        Server: App-webs/2.0\r\n\
        WWW-Authenticate: Basic realm="Hikvision IP Camera"\r\n\
        \r\n
        """
        let httpService = LANScanner.parseHTTPFingerprint(
            from: Data(httpBanner.utf8),
            port: 80,
            isTLS: false
        )
        XCTAssertEqual(httpService.port, 80)
        XCTAssertEqual(httpService.protocolHint, .http)
        XCTAssertEqual(httpService.serverHeader, "App-webs/2.0")
        XCTAssertEqual(httpService.authScheme, "Basic")
        XCTAssertEqual(httpService.vendorHint, "Hikvision")

        let rtspBanner = """
        RTSP/1.0 200 OK\r\n\
        CSeq: 1\r\n\
        Server: LIVE555 Streaming Media\r\n\
        Public: OPTIONS, DESCRIBE, SETUP, TEARDOWN, PLAY, PAUSE\r\n\
        \r\n
        """
        let rtspService = LANScanner.parseRTSPFingerprint(
            from: Data(rtspBanner.utf8),
            port: 554
        )
        XCTAssertEqual(rtspService.port, 554)
        XCTAssertEqual(rtspService.protocolHint, .rtsp)
        XCTAssertEqual(rtspService.vendorHint, "Live555 RTSP")
    }
}
