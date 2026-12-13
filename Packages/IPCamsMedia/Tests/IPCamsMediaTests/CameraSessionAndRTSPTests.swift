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

    func testAACAudioDecoderInlineDataAndRepeatedDecodeDisposeCycles() async {
        let decoder = AACAudioDecoder()

        // Empty payload must safely return nil
        XCTAssertNil(decoder.decode(frameData: Data(), sampleRate: 8000, channels: 1))

        // Exercise small inline Data payloads (1...14 bytes, Swift inline Data representation)
        // across 8kHz / 16kHz and mono / stereo without EXC_BAD_ACCESS.
        for length in 1...14 {
            let payload = Data((0..<length).map { UInt8(($0 * 37 + 0x21) & 0xFF) })
            _ = decoder.decode(frameData: payload, sampleRate: 8000, channels: 1)
            _ = decoder.decode(frameData: payload, sampleRate: 8000, channels: 2)
            _ = decoder.decode(frameData: payload, sampleRate: 16000, channels: 1)
        }
        decoder.dispose()

        // Repeated decode/dispose cycles and concurrent access must not race or crash.
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<4 {
                group.addTask {
                    for iter in 0..<25 {
                        let inlineSize = (iter % 14) + 1
                        let bytes = Data((0..<inlineSize).map { UInt8(($0 + worker + iter) & 0xFF) })
                        _ = decoder.decode(frameData: bytes, sampleRate: 8000, channels: 1)
                        if iter % 5 == 0 {
                            decoder.dispose()
                        }
                    }
                }
            }
        }
        decoder.dispose()

        // Verify muted CameraAudioEngine without PCM tap skips decoding safely
        let engine = CameraAudioEngine(cameraID: UUID())
        engine.setMuted(true)
        let packet = EncodedAudioPacket(
            streamEpoch: 1,
            codec: .aac,
            pts: 0.0,
            sampleRate: 8000,
            channelCount: 1,
            data: Data([0x01, 0x02, 0x03, 0x04])
        )
        engine.ingestAudioPacket(packet)
        engine.stop()
    }
}
