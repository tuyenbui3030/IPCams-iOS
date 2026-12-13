import XCTest
@testable import IPCamsCore

final class GridLayoutAndModelsTests: XCTestCase {
    func testAllGridLayoutsCellCountsAndTilingGeometry() {
        let expectedCounts: [GridLayout: Int] = [
            .single: 1,
            .twoVertical: 2,
            .twoHorizontal: 2,
            .three: 3,
            .grid2x2: 4,
            .grid2x3: 6,
            .grid3x2: 6,
            .grid3x3: 9,
            .grid2x4: 8,
            .grid2x5: 10,
            .grid3x4: 12,
            .grid3x5: 15,
            .grid3x6: 18,
            .grid4x4: 16,
            .grid5x5: 25,
            .oneBigFourSmall: 5,
            .oneBigFiveSmall: 6,
            .oneBigTwelveSmall: 13,
            .twoBigEightSmall: 10,
            .threeBigFourSmall: 7
        ]

        XCTAssertEqual(GridLayout.allCases.count, expectedCounts.count)

        let bounds = NormalizedRect(x: 0, y: 0, width: 100, height: 100)
        for layout in GridLayout.allCases {
            XCTAssertEqual(layout.cellCount, expectedCounts[layout], "Mismatch for \(layout)")
            let rects = layout.cellRects(in: bounds)
            XCTAssertEqual(rects.count, layout.cellCount, "Rect count mismatch for \(layout)")

            // Total area should equal bounds area (10,000) without overlaps or gaps.
            let totalArea = rects.reduce(0.0) { $0 + $1.area }
            XCTAssertEqual(totalArea, bounds.area, accuracy: 0.001, "Coverage mismatch for \(layout)")

            for i in 0..<rects.count {
                XCTAssertGreaterThanOrEqual(rects[i].minX, bounds.minX - 0.0001)
                XCTAssertGreaterThanOrEqual(rects[i].minY, bounds.minY - 0.0001)
                XCTAssertLessThanOrEqual(rects[i].maxX, bounds.maxX + 0.0001)
                XCTAssertLessThanOrEqual(rects[i].maxY, bounds.maxY + 0.0001)
                for j in (i + 1)..<rects.count {
                    XCTAssertFalse(rects[i].intersects(rects[j]), "Overlap in \(layout) between \(i) and \(j)")
                }
            }
        }
    }

    func testMotion16x9BitmaskHelpers() {
        var motion = MotionSettings(enabled: true, sensitivity: 0.75)
        XCTAssertEqual(motion.gridMaskHex, MotionSettings.allEnabledGridMaskHex)
        XCTAssertEqual(motion.gridMaskHex.count, 36)
        XCTAssertEqual(motion.activeCellCount, 144)
        XCTAssertTrue(motion.isCellEnabled(column: 15, row: 8))

        motion.setCell(column: 0, row: 0, enabled: false)
        motion.setCell(column: 15, row: 8, enabled: false)
        XCTAssertFalse(motion.isCellEnabled(column: 0, row: 0))
        XCTAssertFalse(motion.isCellEnabled(column: 15, row: 8))
        XCTAssertTrue(motion.isCellEnabled(column: 1, row: 0))
        XCTAssertEqual(motion.activeCellCount, 142)

        let matrix = MotionSettings.decodeGridMask(motion.gridMaskHex)
        XCTAssertEqual(matrix.count, 9)
        XCTAssertEqual(matrix.first?.count, 16)
        XCTAssertEqual(MotionSettings.encodeGridMask(matrix), motion.gridMaskHex)

        let empty = MotionSettings(gridMaskHex: MotionSettings.allDisabledGridMaskHex)
        XCTAssertEqual(empty.activeCellCount, 0)
    }

    func testCoreModelsCodableRoundTrips() throws {
        let camera = CameraConfig(
            name: "Driveway",
            vendorId: "Reolink",
            modelId: "RLC-810A",
            protocolMode: .rtspTCP,
            streamProfile: .main,
            authMethod: .digest,
            tlsPolicy: .modernStrict,
            homeEndpoint: NetworkEndpoint(host: "192.168.1.40", port: 554, path: "/h264Preview_01_main"),
            remoteEndpoint: NetworkEndpoint(host: "home.example.net", port: 8554, useTLS: true),
            homeWiFiSSIDs: ["Home5G"],
            mainStreamPath: "/h264Preview_01_main",
            subStreamPath: "/h264Preview_01_sub",
            snapshotPath: "/cgi-bin/api.cgi?cmd=Snap",
            username: "viewer",
            credentialKeychainID: "cred-1",
            tags: ["Exterior", "Front"],
            ptz: PTZSettings(supported: true, presets: [PTZPreset(id: 1, name: "Gate")], invertPan: true),
            motion: MotionSettings(enabled: true, sensitivity: 0.8, onCameraMotion: true, autoZoomTrack: true),
            ai: AISettings(enabled: true, runOnlyOnMotion: true, detectPerson: true, detectVehicle: true),
            recording: RecordingSettings(enabled: true, destinations: [.local, .telegram]),
            transform: VideoTransform(rotationDegrees: 90, flipHorizontal: true),
            audioEnabled: true,
            batteryPercent: 88,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let dashboard = Dashboard(
            name: "Main",
            tagFilter: "Exterior",
            layout: .oneBigFiveSmall,
            cameraIDs: [camera.id],
            sequenceModeEnabled: true,
            sequenceIntervalSeconds: 20
        )

        let event = CameraEvent(
            cameraID: camera.id,
            cameraName: camera.name,
            kind: .person,
            source: .onvifProfileG,
            timestamp: Date(timeIntervalSince1970: 1_700_000_123),
            durationSeconds: 12.5,
            thumbnailPath: "/thumbs/1.jpg",
            videoPath: "/clips/1.mp4",
            confidence: 0.92,
            roiNormalized: NormalizedRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
            isPinned: true,
            uploadedDestinations: [.local, .cloud]
        )

        let settings = AppSettings(
            powerSafeMode: true,
            dimScreenOnIdle: false,
            keepScreenAwake: true,
            darkModeOnly: true,
            appLockEnabled: true,
            biometricEnabled: true,
            localQuotaMB: 10240,
            cloudQuotaMB: 4096,
            ftpQuotaMB: 2048,
            telegramBotTokenKeychainID: "tg-bot",
            telegramChatID: "-1001234",
            webhookURL: "https://hooks.example.com/cam",
            backgroundAudioEnabled: true,
            defaultDecoderPreference: .videoToolboxBitmap,
            homeWiFiSSIDs: ["Home5G"]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        XCTAssertEqual(try decoder.decode(CameraConfig.self, from: encoder.encode(camera)), camera)
        XCTAssertEqual(try decoder.decode(Dashboard.self, from: encoder.encode(dashboard)), dashboard)
        XCTAssertEqual(try decoder.decode(CameraEvent.self, from: encoder.encode(event)), event)
        XCTAssertEqual(try decoder.decode(AppSettings.self, from: encoder.encode(settings)), settings)
    }

    func testPortraitOrientationAwareGridLayoutsAndColumnCounts() {
        let bounds = NormalizedRect(x: 0, y: 0, width: 100, height: 100)
        for layout in GridLayout.allCases {
            let portraitRects = layout.normalizedCellRects(isPortrait: true)
            XCTAssertEqual(portraitRects.count, layout.cellCount, "Portrait count mismatch for \(layout)")

            let mapped = portraitRects.map {
                NormalizedRect(
                    x: $0.x * bounds.width,
                    y: $0.y * bounds.height,
                    width: $0.width * bounds.width,
                    height: $0.height * bounds.height
                )
            }
            let totalArea = mapped.reduce(0.0) { $0 + $1.area }
            XCTAssertEqual(totalArea, bounds.area, accuracy: 0.001, "Portrait coverage mismatch for \(layout)")

            for i in 0..<mapped.count {
                XCTAssertGreaterThanOrEqual(mapped[i].minX, -0.0001)
                XCTAssertGreaterThanOrEqual(mapped[i].minY, -0.0001)
                XCTAssertLessThanOrEqual(mapped[i].maxX, 100.0001)
                XCTAssertLessThanOrEqual(mapped[i].maxY, 100.0001)
                for j in (i + 1)..<mapped.count {
                    XCTAssertFalse(mapped[i].intersects(mapped[j]), "Portrait overlap in \(layout) between \(i) and \(j)")
                }
            }
        }

        // .grid2x5 transposes to 2 columns x 5 rows in Portrait
        let grid2x5Portrait = GridLayout.grid2x5.normalizedCellRects(isPortrait: true)
        XCTAssertEqual(grid2x5Portrait.count, 10)
        XCTAssertEqual(Set(grid2x5Portrait.map { ($0.x * 1000).rounded() }).count, 2)
        XCTAssertEqual(Set(grid2x5Portrait.map { ($0.y * 1000).rounded() }).count, 5)
        XCTAssertEqual(grid2x5Portrait[0].width, 0.5, accuracy: 0.0001)
        XCTAssertEqual(grid2x5Portrait[0].height, 0.2, accuracy: 0.0001)

        // .oneBigFourSmall places hero full-width on top in Portrait
        let heroPortrait = GridLayout.oneBigFourSmall.normalizedCellRects(isPortrait: true)
        XCTAssertEqual(heroPortrait[0], NormalizedRect(x: 0.0, y: 0.0, width: 1.0, height: 0.5))
        XCTAssertEqual(heroPortrait[1], NormalizedRect(x: 0.0, y: 0.5, width: 0.5, height: 0.25))
        XCTAssertEqual(heroPortrait[4], NormalizedRect(x: 0.5, y: 0.75, width: 0.5, height: 0.25))

        // portraitColumnCount() checks
        XCTAssertEqual(GridLayout.single.portraitColumnCount(), 1)
        XCTAssertEqual(GridLayout.twoVertical.portraitColumnCount(), 1)
        XCTAssertEqual(GridLayout.grid2x5.portraitColumnCount(), 2)
        XCTAssertEqual(GridLayout.oneBigFourSmall.portraitColumnCount(), 2)
        XCTAssertEqual(GridLayout.oneBigFiveSmall.portraitColumnCount(), 3)
        XCTAssertEqual(GridLayout.grid3x6.portraitColumnCount(), 3)
        XCTAssertEqual(GridLayout.grid4x4.portraitColumnCount(), 4)
        XCTAssertEqual(GridLayout.grid5x5.portraitColumnCount(), 4)

        #if canImport(CoreGraphics)
        // 4:3 iPad Landscape (1366x1024) adapts 1b4s to widescreen top hero (65%) + 4-across bottom strip (35%)
        let iPadLandscapeBounds = CGRect(x: 0, y: 0, width: 1366, height: 1024)
        let iPad1b4sRects = GridLayout.oneBigFourSmall.cellRects(in: iPadLandscapeBounds, spacing: 0, adaptToOrientation: true)
        XCTAssertEqual(iPad1b4sRects.count, 5)
        XCTAssertEqual(iPad1b4sRects[0].width, 1366, accuracy: 0.5)
        XCTAssertEqual(iPad1b4sRects[0].height, 1024 * 0.65, accuracy: 0.5)
        XCTAssertEqual(iPad1b4sRects[1].width, 1366 * 0.25, accuracy: 0.5)
        XCTAssertEqual(iPad1b4sRects[4].maxX, 1366, accuracy: 0.5)
        #endif
    }
}
