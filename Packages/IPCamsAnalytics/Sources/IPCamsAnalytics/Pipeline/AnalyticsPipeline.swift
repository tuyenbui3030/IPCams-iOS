import Foundation
import IPCamsCore
import IPCamsMedia

/// Output produced for a single video frame processed by `AnalyticsPipeline`.
public struct AnalyticsFrameOutput: Sendable {
    public let motion: MotionDetectionResult?
    public let aiDetections: [AIDetectionResult]
    public let emittedEvents: [CameraEvent]

    public init(
        motion: MotionDetectionResult? = nil,
        aiDetections: [AIDetectionResult] = [],
        emittedEvents: [CameraEvent] = []
    ) {
        self.motion = motion
        self.aiDetections = aiDetections
        self.emittedEvents = emittedEvents
    }
}

/// Unified per-camera analytics coordinator wiring:
/// `MotionDetector` -> `OnDeviceAIDetector` (with motion ROI) -> `AudioAlarmDetector` -> `CameraEvent` stream -> `AlertDispatcher`.
public actor AnalyticsPipeline {
    public let cameraID: UUID
    public private(set) var cameraName: String
    public private(set) var motionSettings: MotionSettings
    public private(set) var aiSettings: AISettings

    public let motionDetector: MotionDetector
    public let aiDetector: OnDeviceAIDetector
    public let audioDetector: AudioAlarmDetector
    public let alertDispatcher: AlertDispatcher?

    /// Primary `AsyncStream<CameraEvent>` for observing emitted analytics events.
    public nonisolated let events: AsyncStream<CameraEvent>

    private let primaryContinuation: AsyncStream<CameraEvent>.Continuation
    private var subscribers: [UUID: AsyncStream<CameraEvent>.Continuation] = [:]

    public init(
        camera: CameraConfig,
        audioConfiguration: AudioAlarmConfiguration = AudioAlarmConfiguration(enabled: false),
        motionDetector: MotionDetector? = nil,
        aiDetector: OnDeviceAIDetector? = nil,
        audioDetector: AudioAlarmDetector? = nil,
        alertDispatcher: AlertDispatcher? = nil
    ) {
        self.cameraID = camera.id
        self.cameraName = camera.name
        self.motionSettings = camera.motion
        self.aiSettings = camera.ai

        self.motionDetector = motionDetector ?? MotionDetector(settings: camera.motion)
        self.aiDetector = aiDetector ?? OnDeviceAIDetector(settings: camera.ai)
        self.audioDetector = audioDetector ?? AudioAlarmDetector(configuration: audioConfiguration)
        self.alertDispatcher = alertDispatcher

        let (stream, continuation) = AsyncStream<CameraEvent>.makeStream()
        self.events = stream
        self.primaryContinuation = continuation
    }

    /// Creates an additional independent `AsyncStream<CameraEvent>` subscription.
    public func subscribe() -> AsyncStream<CameraEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<CameraEvent>.makeStream()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id: id) }
        }
        return stream
    }

    /// Updates camera name, motion settings, and AI settings dynamically.
    public func updateCamera(_ camera: CameraConfig) async {
        cameraName = camera.name
        motionSettings = camera.motion
        aiSettings = camera.ai
        await motionDetector.updateSettings(camera.motion)
        await aiDetector.updateSettings(camera.ai)
    }

    /// Updates audio alarm configuration dynamically.
    public func updateAudioConfiguration(_ configuration: AudioAlarmConfiguration) async {
        await audioDetector.updateConfiguration(configuration)
    }

    /// Resets motion, AI throttling, and audio detector states for this camera.
    public func reset() async {
        await motionDetector.reset()
        await aiDetector.resetThrottling(for: cameraID)
        await audioDetector.reset(for: cameraID)
    }

    /// Finishes the event stream and all subscriber streams.
    public func finish() {
        primaryContinuation.finish()
        for continuation in subscribers.values {
            continuation.finish()
        }
        subscribers.removeAll()
    }

    /// Processes a decoded video frame through `MotionDetector` and `OnDeviceAIDetector`,
    /// emitting `CameraEvent` values and dispatching alerts.
    @discardableResult
    public func processVideoFrame(
        _ frame: DecodedVideoFrame,
        snapshotData: Data? = nil,
        videoData: Data? = nil,
        now: Date? = nil
    ) async throws -> AnalyticsFrameOutput {
        let evaluationDate = now ?? frame.receivedAt
        var emitted: [CameraEvent] = []

        var motionResult: MotionDetectionResult?
        if motionSettings.enabled {
            motionResult = await motionDetector.process(frame: frame, now: evaluationDate)
            if let motionResult {
                let motionEvent = motionResult.toCameraEvent(cameraName: cameraName)
                emitted.append(motionEvent)
                await emitAndDispatch(
                    event: motionEvent,
                    snapshotData: snapshotData,
                    videoData: videoData,
                    now: evaluationDate
                )
            }
        }

        var aiResults: [AIDetectionResult] = []
        if aiSettings.enabled {
            let shouldRunAI = !aiSettings.runOnlyOnMotion || motionResult != nil
            if shouldRunAI {
                let aiFrame = motionResult?.confirmationFrame ?? frame
                aiResults = try await aiDetector.process(
                    frame: aiFrame,
                    motionROI: motionResult?.roiNormalized,
                    overrideSettings: aiSettings,
                    now: evaluationDate
                )

                for detection in aiResults {
                    let aiEvent = detection.toCameraEvent(cameraName: cameraName)
                    emitted.append(aiEvent)
                    await emitAndDispatch(
                        event: aiEvent,
                        snapshotData: snapshotData,
                        videoData: videoData,
                        now: evaluationDate
                    )
                }
            }
        }

        return AnalyticsFrameOutput(
            motion: motionResult,
            aiDetections: aiResults,
            emittedEvents: emitted
        )
    }

    /// Processes an `AudioPCMFrame` through `AudioAlarmDetector`,
    /// emitting a `.sound` `CameraEvent` and dispatching alerts when triggered.
    @discardableResult
    public func processAudioFrame(
        _ frame: AudioPCMFrame,
        now: Date = Date()
    ) async -> AudioAlarmEvent? {
        guard let alarm = await audioDetector.process(frame: frame, now: now) else {
            return nil
        }

        let soundEvent = alarm.toCameraEvent(cameraName: cameraName)
        await emitAndDispatch(event: soundEvent, snapshotData: nil, videoData: nil, now: now)
        return alarm
    }

    // MARK: - Private Helpers

    private func emitAndDispatch(
        event: CameraEvent,
        snapshotData: Data?,
        videoData: Data?,
        now: Date
    ) async {
        primaryContinuation.yield(event)
        for continuation in subscribers.values {
            continuation.yield(event)
        }
        if let alertDispatcher {
            _ = await alertDispatcher.dispatch(
                event: event,
                snapshotData: snapshotData,
                videoData: videoData,
                now: now
            )
        }
    }

    private func removeSubscriber(id: UUID) {
        subscribers.removeValue(forKey: id)
    }
}
