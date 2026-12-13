import XCTest
@testable import IPCamsCore

final class IPCamsBackupCodecTests: XCTestCase {
    func testBackupExportImportRoundTripWithCredentials() throws {
        let camera = CameraConfig(
            name: "Front Porch",
            vendorId: "Hikvision",
            modelId: "DS-2CD2",
            protocolMode: .rtspTCP,
            authMethod: .digest,
            tlsPolicy: .allowSelfSigned,
            homeEndpoint: NetworkEndpoint(host: "192.168.1.64", port: 554),
            remoteEndpoint: NetworkEndpoint(host: "cam.example.com", port: 8554, useTLS: true),
            homeWiFiSSIDs: ["HomeWiFi"],
            mainStreamPath: "/Streaming/Channels/101",
            subStreamPath: "/Streaming/Channels/102",
            username: "admin",
            credentialKeychainID: "cam-front-porch",
            tags: ["Outdoor"],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let dashboard = Dashboard(
            name: "Outdoor",
            tagFilter: "Outdoor",
            layout: .grid2x2,
            cameraIDs: [camera.id],
            sequenceModeEnabled: true,
            sequenceIntervalSeconds: 15
        )
        let settings = AppSettings(
            powerSafeMode: true,
            appLockEnabled: true,
            biometricEnabled: true,
            localQuotaMB: 8192,
            homeWiFiSSIDs: ["HomeWiFi"]
        )

        let codec = IPCamsBackupCodec()
        let doc = codec.makeDocument(
            cameras: [camera],
            dashboards: [dashboard],
            settings: settings,
            credentials: ["cam-front-porch": "super-secret-password"],
            includeCredentials: true,
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let encoded = try codec.encode(doc)
        let decoded = try codec.decode(encoded)

        XCTAssertEqual(decoded, doc)
        XCTAssertTrue(decoded.includesCredentials)
        XCTAssertEqual(decoded.credentials?["cam-front-porch"], "super-secret-password")
    }

    func testCredentialRedactionExcludesSecrets() throws {
        let camera = CameraConfig(
            name: "Garage",
            homeEndpoint: NetworkEndpoint(host: "192.168.1.70", port: 554),
            username: "admin",
            credentialKeychainID: "cam-garage"
        )
        let settings = AppSettings(telegramBotTokenKeychainID: "tg-token")

        let codec = IPCamsBackupCodec()
        let doc = codec.makeDocument(
            cameras: [camera],
            dashboards: [],
            settings: settings,
            credentials: [
                "cam-garage": "top-secret-cam-pass",
                "tg-token": "123456:telegram-secret"
            ],
            includeCredentials: false,
            redactCredentialReferences: true
        )

        XCTAssertFalse(doc.includesCredentials)
        XCTAssertNil(doc.credentials)
        XCTAssertNil(doc.cameras.first?.credentialKeychainID)
        XCTAssertNil(doc.settings.telegramBotTokenKeychainID)

        let data = try codec.encode(doc)
        let jsonString = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("top-secret-cam-pass"))
        XCTAssertFalse(jsonString.contains("123456:telegram-secret"))

        let decoded = try codec.decode(data)
        XCTAssertNil(decoded.credentials)
        XCTAssertFalse(decoded.includesCredentials)
    }

    func testMergeAndReplaceImportModes() {
        let cam1 = CameraConfig(name: "Cam 1", homeEndpoint: NetworkEndpoint(host: "10.0.0.1", port: 554))
        let cam2 = CameraConfig(name: "Cam 2", homeEndpoint: NetworkEndpoint(host: "10.0.0.2", port: 554))
        var cam1Updated = cam1
        cam1Updated.name = "Cam 1 Renamed"

        let codec = IPCamsBackupCodec()
        let incoming = codec.makeDocument(
            cameras: [cam1Updated, cam2],
            dashboards: [],
            settings: .default
        )

        let mergeResult = codec.applyImport(
            incoming,
            mode: .merge,
            existingCameras: [cam1],
            existingDashboards: [],
            existingSettings: .default
        )
        XCTAssertEqual(mergeResult.cameras.count, 2)
        XCTAssertEqual(mergeResult.updatedCameraCount, 1)
        XCTAssertEqual(mergeResult.addedCameraCount, 1)
        XCTAssertEqual(mergeResult.cameras.first(where: { $0.id == cam1.id })?.name, "Cam 1 Renamed")

        let replaceResult = codec.applyImport(
            codec.makeDocument(cameras: [cam2], dashboards: [], settings: .default),
            mode: .replace,
            existingCameras: [cam1],
            existingDashboards: [],
            existingSettings: .default
        )
        XCTAssertEqual(replaceResult.cameras, [cam2])
    }
}
