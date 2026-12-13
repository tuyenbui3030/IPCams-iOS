import Foundation
import IPCamsCore
import XCTest
@testable import IPCamsMedia

final class CameraSessionAndRTSPTests: XCTestCase {
    @MainActor
    func testDefaultPortURLFormatting() {
        let httpsEndpoint = NetworkEndpoint(
            host: "test-streams.mux.dev",
            port: 443,
            path: "/x36xhzz/x36xhzz.m3u8",
            useTLS: true
        )
        let httpsConfig = CameraConfig(
            name: "Demo HLS",
            protocolMode: .httpVideo,
            homeEndpoint: httpsEndpoint,
            mainStreamPath: "/x36xhzz/x36xhzz.m3u8"
        )
        let httpsController = CameraSessionController(config: httpsConfig, quotaManager: nil)
        XCTAssertEqual(
            httpsController.buildStreamURL(endpoint: httpsEndpoint)?.absoluteString,
            "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
        )

        let httpEndpoint = NetworkEndpoint(
            host: "192.168.1.50",
            port: 80,
            path: "/live/stream.m3u8",
            useTLS: false
        )
        let httpConfig = CameraConfig(
            name: "HTTP HLS",
            protocolMode: .httpVideo,
            homeEndpoint: httpEndpoint,
            mainStreamPath: "/live/stream.m3u8"
        )
        let httpController = CameraSessionController(config: httpConfig, quotaManager: nil)
        XCTAssertEqual(
            httpController.buildStreamURL(endpoint: httpEndpoint)?.absoluteString,
            "http://192.168.1.50/live/stream.m3u8"
        )

        let rtspEndpoint = NetworkEndpoint(
            host: "192.168.1.60",
            port: 554,
            path: "/cam/realmonitor?channel=1&subtype=0",
            useTLS: false
        )
        let rtspConfig = CameraConfig(
            name: "Imou Cam",
            protocolMode: .rtspTCP,
            homeEndpoint: rtspEndpoint,
            mainStreamPath: "/cam/realmonitor?channel=1&subtype=0"
        )
        let rtspController = CameraSessionController(config: rtspConfig, quotaManager: nil)
        XCTAssertEqual(
            rtspController.buildStreamURL(endpoint: rtspEndpoint)?.absoluteString,
            "rtsp://192.168.1.60:554/cam/realmonitor?channel=1&subtype=0"
        )

        let customPortEndpoint = NetworkEndpoint(
            host: "cam.example.com",
            port: 8443,
            path: "/stream.m3u8",
            useTLS: true
        )
        let customConfig = CameraConfig(
            name: "Custom Port HTTPS",
            protocolMode: .httpVideo,
            homeEndpoint: customPortEndpoint,
            mainStreamPath: "/stream.m3u8"
        )
        let customController = CameraSessionController(config: customConfig, quotaManager: nil)
        XCTAssertEqual(
            customController.buildStreamURL(endpoint: customPortEndpoint)?.absoluteString,
            "https://cam.example.com:8443/stream.m3u8"
        )
    }

    func testRTSPClientErrorLocalizedDescriptions() {
        let cases: [(RTSPClientError, String)] = [
            (.invalidURL("missing host"), "missing host"),
            (.connectionFailed("connection refused"), "connection refused"),
            (.timeout("RTSP response timeout"), "RTSP response timeout"),
            (.protocolError("Invalid SDP"), "Invalid SDP"),
            (.unauthorized, "401"),
            (.httpStatusError(statusCode: 451, reason: "Parameter Not Understood"), "451"),
            (.unsupportedTransport("p2p"), "p2p"),
            (.disconnected, "disconnected")
        ]

        for (err, expectedFragment) in cases {
            let localized = (err as LocalizedError).errorDescription
            XCTAssertNotNil(localized)
            XCTAssertFalse(localized?.isEmpty ?? true)
            XCTAssertTrue(
                err.localizedDescription.localizedCaseInsensitiveContains(expectedFragment),
                "Expected '\(err.localizedDescription)' to contain '\(expectedFragment)'"
            )
        }
    }
}
