import Foundation
import IPCamsCore
import IPCamsMedia
import XCTest
@testable import IPCamsAnalytics

private actor MockLocalNotificationDeliverer: LocalNotificationDelivering {
    private(set) var deliveredPayloads: [LocalNotificationPayload] = []

    func requestAuthorization() async throws -> Bool {
        true
    }

    func deliver(_ payload: LocalNotificationPayload) async throws {
        deliveredPayloads.append(payload)
    }
}

private actor MockAlertHTTPTransport: AlertHTTPTransport {
    private(set) var recordedRequests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        let url = request.url ?? URL(string: "https://example.com")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data("{\"ok\":true}".utf8), response)
    }
}

private final class MockThermalStateProvider: ThermalStateProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var level: ThermalPressureLevel

    init(level: ThermalPressureLevel = .nominal) {
        self.level = level
    }

    func setLevel(_ newLevel: ThermalPressureLevel) {
        lock.lock()
        level = newLevel
        lock.unlock()
    }

    func currentThermalPressure() -> ThermalPressureLevel {
        lock.lock()
        defer { lock.unlock() }
        return level
    }
}

private actor MockAIBackend: AIInferenceBackend {
    private(set) var callCount = 0
    private(set) var lastROI: NormalizedRect?
    var resultsToReturn: [AIDetectionResult] = []

    func setResults(_ results: [AIDetectionResult]) {
        resultsToReturn = results
    }

    func detect(
        in frame: DecodedVideoFrame,
        settings: AISettings,
        regionOfInterest: NormalizedRect?,
        customModel: CustomCoreMLDetectorModel?,
        evaluationDate: Date
    ) async throws -> [AIDetectionResult] {
        callCount += 1
        lastROI = regionOfInterest
        return resultsToReturn
    }
}

final class AudioAlarmAndAlertsTests: XCTestCase {
    private let cameraID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    func testAudioAlarmDetectorThresholdAndCooldown() async {
        let detector = AudioAlarmDetector(
            configuration: AudioAlarmConfiguration(
                enabled: true,
                thresholdDecibels: -25.0,
                debounceDuration: 0.0,
                cooldownSeconds: 10.0
            )
        )

        // Quiet frame (-40 dBFS, amplitude 0.01) -> no alarm.
        let quietFrame = AudioPCMFrame(
            cameraID: cameraID,
            timestamp: 1.0,
            sampleRate: 48_000,
            channelCount: 1,
            samples: [Float](repeating: 0.01, count: 512)
        )
        let quietResult = await detector.process(frame: quietFrame)
        XCTAssertNil(quietResult)

        // Loud frame (-6 dBFS, amplitude 0.5) -> triggers alarm.
        let loud1 = AudioPCMFrame(
            cameraID: cameraID,
            timestamp: 2.0,
            sampleRate: 48_000,
            channelCount: 1,
            samples: [Float](repeating: 0.5, count: 512)
        )
        let alarm1 = await detector.process(frame: loud1)
        XCTAssertNotNil(alarm1)
        XCTAssertEqual(alarm1?.cameraID, cameraID)
        XCTAssertGreaterThanOrEqual(alarm1?.decibels ?? -100, -25.0)

        // Second loud frame during 10s cooldown (at t = 6.0s) -> suppressed.
        let loud2 = AudioPCMFrame(
            cameraID: cameraID,
            timestamp: 6.0,
            sampleRate: 48_000,
            channelCount: 1,
            samples: [Float](repeating: 0.5, count: 512)
        )
        let suppressed = await detector.process(frame: loud2)
        XCTAssertNil(suppressed)

        // Loud frame after cooldown expires (at t = 12.5s, delta = 10.5s) -> triggers again.
        let loud3 = AudioPCMFrame(
            cameraID: cameraID,
            timestamp: 12.5,
            sampleRate: 48_000,
            channelCount: 1,
            samples: [Float](repeating: 0.5, count: 512)
        )
        let alarm2 = await detector.process(frame: loud3)
        XCTAssertNotNil(alarm2)
    }

    func testAudioAlarmDetectorDebounceDuration() async {
        let detector = AudioAlarmDetector(
            configuration: AudioAlarmConfiguration(
                enabled: true,
                thresholdDecibels: -20.0,
                debounceDuration: 1.0,
                cooldownSeconds: 5.0
            )
        )

        let loudSamples = [Float](repeating: 0.4, count: 256)
        // t = 0.0 -> starts loud window, sustained 0.0 < 1.0 -> nil.
        let frame0 = AudioPCMFrame(cameraID: cameraID, timestamp: 0.0, sampleRate: 16_000, channelCount: 1, samples: loudSamples)
        let result0 = await detector.process(frame: frame0)
        XCTAssertNil(result0)

        // t = 0.5 -> sustained 0.5 < 1.0 -> nil.
        let frame1 = AudioPCMFrame(cameraID: cameraID, timestamp: 0.5, sampleRate: 16_000, channelCount: 1, samples: loudSamples)
        let result1 = await detector.process(frame: frame1)
        XCTAssertNil(result1)

        // t = 1.1 -> sustained 1.1 >= 1.0 -> fires!
        let frame2 = AudioPCMFrame(cameraID: cameraID, timestamp: 1.1, sampleRate: 16_000, channelCount: 1, samples: loudSamples)
        let fired = await detector.process(frame: frame2)
        XCTAssertNotNil(fired)
    }

    func testAlertSoundCatalogHas14NamedTones() {
        XCTAssertEqual(AlertSound.allCases.count, 14)
        let uniqueNames = Set(AlertSound.allCases.map(\.displayName))
        XCTAssertEqual(uniqueNames.count, 14)
    }

    func testWebhookPayloadEncodingAndRequestBuilder() throws {
        let roi = NormalizedRect(x: 0.25, y: 0.2, width: 0.3, height: 0.4)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_500)
        let event = CameraEvent(
            cameraID: cameraID,
            cameraName: "Front Door",
            kind: .person,
            source: .local,
            timestamp: timestamp,
            confidence: 0.92,
            roiNormalized: roi
        )

        let config = WebhookAlertConfiguration(
            url: URL(string: "https://hooks.example.com/ipcams")!,
            headers: ["X-API-Key": "secret-123"]
        )
        let payload = WebhookEventPayload(event: event)
        let request = try AlertDispatcher.makeWebhookRequest(configuration: config, payload: payload)

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "secret-123")

        let body = try XCTUnwrap(request.httpBody)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(jsonObject["cameraID"] as? String, cameraID.uuidString)
        XCTAssertEqual(jsonObject["eventKind"] as? String, EventKind.person.rawValue)
        XCTAssertNotNil(jsonObject["timestamp"] as? String)
        XCTAssertEqual(jsonObject["confidence"] as? Double ?? 0, 0.92, accuracy: 0.0001)

        let roiDict = try XCTUnwrap(jsonObject["roi"] as? [String: Double])
        XCTAssertEqual(roiDict["x"] ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(roiDict["y"] ?? -1, 0.2, accuracy: 0.0001)
        XCTAssertEqual(roiDict["width"] ?? -1, 0.3, accuracy: 0.0001)
        XCTAssertEqual(roiDict["height"] ?? -1, 0.4, accuracy: 0.0001)
    }

    func testTelegramMultipartRequestBuilders() throws {
        let config = TelegramAlertConfiguration(
            botToken: "123456:ABC-TOKEN",
            chatID: "-100998877"
        )
        let boundary = "TestBoundary42"

        let photoBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
        let photoReq = try AlertDispatcher.makeTelegramSendPhotoRequest(
            configuration: config,
            photoData: photoBytes,
            filename: "front.jpg",
            caption: "Person detected",
            boundary: boundary
        )

        XCTAssertEqual(photoReq.httpMethod, "POST")
        XCTAssertEqual(photoReq.url?.absoluteString, "https://api.telegram.org/bot123456:ABC-TOKEN/sendPhoto")
        XCTAssertEqual(
            photoReq.value(forHTTPHeaderField: "Content-Type"),
            "multipart/form-data; boundary=TestBoundary42"
        )

        let photoBody = try XCTUnwrap(photoReq.httpBody)
        let bodyPrefix = String(decoding: photoBody, as: UTF8.self)
        XCTAssertTrue(bodyPrefix.contains("name=\"chat_id\"\r\n\r\n-100998877\r\n"))
        XCTAssertTrue(bodyPrefix.contains("name=\"caption\"\r\n\r\nPerson detected\r\n"))
        XCTAssertTrue(bodyPrefix.contains("name=\"photo\"; filename=\"front.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n"))
        XCTAssertTrue(bodyPrefix.contains("--TestBoundary42--\r\n"))
        XCTAssertNotNil(photoBody.range(of: photoBytes))

        let videoBytes = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70])
        let videoReq = try AlertDispatcher.makeTelegramSendVideoRequest(
            configuration: config,
            videoData: videoBytes,
            filename: "clip.mp4",
            caption: "Motion clip",
            boundary: boundary
        )

        XCTAssertEqual(videoReq.url?.absoluteString, "https://api.telegram.org/bot123456:ABC-TOKEN/sendVideo")
        let videoBody = try XCTUnwrap(videoReq.httpBody)
        let videoStr = String(decoding: videoBody, as: UTF8.self)
        XCTAssertTrue(videoStr.contains("name=\"video\"; filename=\"clip.mp4\"\r\nContent-Type: video/mp4\r\n\r\n"))
        XCTAssertNotNil(videoBody.range(of: videoBytes))
    }

    func testAlertDispatcherCooldownAndMultiChannelDelivery() async {
        let localDeliverer = MockLocalNotificationDeliverer()
        let httpTransport = MockAlertHTTPTransport()

        let dispatcher = AlertDispatcher(
            configuration: AlertDispatcherConfiguration(
                localNotificationsEnabled: true,
                notificationCooldownSeconds: 30.0,
                alertSound: .siren,
                telegram: TelegramAlertConfiguration(botToken: "tok", chatID: "chat1"),
                webhook: WebhookAlertConfiguration(url: URL(string: "https://hooks.example.com/event")!)
            ),
            notificationDeliverer: localDeliverer,
            httpTransport: httpTransport
        )

        let t0 = Date(timeIntervalSince1970: 1_700_001_000)
        let event1 = CameraEvent(
            cameraID: cameraID,
            cameraName: "Nursery",
            kind: .sound,
            timestamp: t0,
            confidence: 0.85
        )
        let report1 = await dispatcher.dispatch(event: event1, now: t0)
        XCTAssertEqual(report1.localNotification, .delivered)
        XCTAssertEqual(report1.telegram, .delivered)
        XCTAssertEqual(report1.webhook, .delivered)

        // Second event 10s later -> local notification skipped due to 30s per-camera cooldown.
        let event2 = CameraEvent(
            cameraID: cameraID,
            cameraName: "Nursery",
            kind: .sound,
            timestamp: t0.addingTimeInterval(10.0),
            confidence: 0.90
        )
        let report2 = await dispatcher.dispatch(event: event2, now: t0.addingTimeInterval(10.0))
        XCTAssertEqual(report2.localNotification, .skippedCooldown)

        let deliveredCount = await localDeliverer.deliveredPayloads.count
        XCTAssertEqual(deliveredCount, 1)
        let httpCount = await httpTransport.recordedRequests.count
        XCTAssertEqual(httpCount, 4)
    }

    func testAnalyticsPipelineMotionToAIAndThermalThrottling() async throws {
        let aiBackend = MockAIBackend()
        let thermalProvider = MockThermalStateProvider(level: .nominal)
        let aiDetector = OnDeviceAIDetector(
            settings: AISettings(enabled: true, runOnlyOnMotion: true, detectPerson: true, confidenceThreshold: 0.7),
            thermalPolicy: AIThermalThrottlingPolicy(
                nominalInterval: 0.1,
                fairInterval: 0.5,
                seriousInterval: 5.0,
                criticalInterval: 10.0
            ),
            backend: aiBackend,
            thermalProvider: thermalProvider
        )

        let expectedDetection = AIDetectionResult(
            cameraID: cameraID,
            kind: .person,
            confidence: 0.91,
            boundingBox: NormalizedRect(x: 0.25, y: 0.2, width: 0.1, height: 0.3),
            label: "Person"
        )
        await aiBackend.setResults([expectedDetection])

        let camera = CameraConfig(
            id: cameraID,
            name: "Porch",
            homeEndpoint: NetworkEndpoint(host: "192.168.1.50"),
            motion: MotionSettings(enabled: true, sensitivity: 0.6),
            ai: AISettings(enabled: true, runOnlyOnMotion: true, detectPerson: true, confidenceThreshold: 0.7)
        )

        let pipeline = AnalyticsPipeline(
            camera: camera,
            audioConfiguration: AudioAlarmConfiguration(enabled: true, thresholdDecibels: -25.0),
            motionDetector: MotionDetector(
                configuration: MotionDetectorConfiguration(
                    warmupDuration: 3.0,
                    networkGapResetSeconds: 10.0,
                    minAnalysisInterval: 0.5,
                    debounceWindowSeconds: 30.0,
                    sensitivity: 0.6
                )
            ),
            aiDetector: aiDetector
        )

        let base = Date(timeIntervalSince1970: 1_700_002_000)
        // Warmup + baseline frames: AI must NOT run because runOnlyOnMotion == true and no confirmed motion yet.
        _ = try await pipeline.processVideoFrame(makeFrame(offset: 0.0, base: base, brightCol: nil))
        _ = try await pipeline.processVideoFrame(makeFrame(offset: 3.5, base: base, brightCol: nil))
        let countBeforeMotion = await aiBackend.callCount
        XCTAssertEqual(countBeforeMotion, 0)

        // Two motion hits at 4.0s and 4.6s -> confirmed motion passes ROI to AI detector!
        _ = try await pipeline.processVideoFrame(makeFrame(offset: 4.0, base: base, brightCol: 4))
        let output = try await pipeline.processVideoFrame(makeFrame(offset: 4.6, base: base, brightCol: 4))

        XCTAssertNotNil(output.motion)
        XCTAssertEqual(output.aiDetections.count, 1)
        XCTAssertEqual(output.emittedEvents.map(\.kind), [.motion, .person])
        let passedROI = await aiBackend.lastROI
        XCTAssertNotNil(passedROI)

        // Under .serious thermal pressure (min interval 5.0s), immediate AI call at 5.2s is throttled.
        thermalProvider.setLevel(.serious)
        let throttledAI = try await aiDetector.process(
            frame: makeFrame(offset: 5.2, base: base, brightCol: 4),
            motionROI: passedROI,
            now: base.addingTimeInterval(5.2)
        )
        XCTAssertTrue(throttledAI.isEmpty)

        // Audio alarm emits `.sound` event on pipeline.events stream.
        let loudFrame = AudioPCMFrame(
            cameraID: cameraID,
            timestamp: 6.0,
            sampleRate: 48_000,
            channelCount: 1,
            samples: [Float](repeating: 0.5, count: 256)
        )
        let alarm = await pipeline.processAudioFrame(loudFrame, now: base.addingTimeInterval(6.0))
        XCTAssertNotNil(alarm)

        await pipeline.finish()
        var streamedKinds: [EventKind] = []
        for await event in pipeline.events {
            streamedKinds.append(event.kind)
        }
        XCTAssertEqual(streamedKinds, [.motion, .person, .sound])
    }

    private func makeFrame(offset: TimeInterval, base: Date, brightCol: Int?) -> DecodedVideoFrame {
        let width = 160
        let height = 90
        var pixels = [UInt8](repeating: 20, count: width * height)
        if let col = brightCol {
            for y in 20..<40 {
                for x in (col * 10)..<((col + 1) * 10) {
                    pixels[y * width + x] = 220
                }
            }
        }
        return DecodedVideoFrame(
            cameraID: cameraID,
            timestamp: offset,
            receivedAt: base.addingTimeInterval(offset),
            width: width,
            height: height,
            lumaPlane: Data(pixels),
            lumaStride: width
        )
    }
}
