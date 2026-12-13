import Foundation
import IPCamsCore
import IPCamsMedia

/// Configuration for `AudioAlarmDetector` (baby-monitor and sound threshold alerts).
public struct AudioAlarmConfiguration: Codable, Sendable, Equatable {
    /// Whether audio alarm monitoring is active.
    public var enabled: Bool
    /// Trigger threshold in dBFS (e.g., `-25.0`, typically in `[-80.0, 0.0]`).
    public var thresholdDecibels: Float
    /// Optional minimum linear RMS amplitude (`[0.0, 1.0]`) required alongside `thresholdDecibels`.
    public var minimumRMSLevel: Float?
    /// Continuous duration (seconds) audio must remain above threshold before firing (default `0.0`).
    public var debounceDuration: TimeInterval
    /// Minimum cooldown interval (seconds) between consecutive alarms (default `15.0`).
    public var cooldownSeconds: TimeInterval

    public static let `default` = AudioAlarmConfiguration()

    public init(
        enabled: Bool = true,
        thresholdDecibels: Float = -25.0,
        minimumRMSLevel: Float? = nil,
        debounceDuration: TimeInterval = 0.0,
        cooldownSeconds: TimeInterval = 15.0
    ) {
        self.enabled = enabled
        self.thresholdDecibels = thresholdDecibels
        self.minimumRMSLevel = minimumRMSLevel.map { max(0.0, $0) }
        self.debounceDuration = max(0.0, debounceDuration)
        self.cooldownSeconds = max(0.0, cooldownSeconds)
    }
}

/// Sound-level alert emitted when `AudioPCMFrame` exceeds configured thresholds.
public struct AudioAlarmEvent: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let cameraID: UUID
    public let timestamp: TimeInterval
    public let detectedAt: Date
    public let decibels: Float
    public let rmsLevel: Float
    public let thresholdDecibels: Float

    public init(
        id: UUID = UUID(),
        cameraID: UUID,
        timestamp: TimeInterval,
        detectedAt: Date = Date(),
        decibels: Float,
        rmsLevel: Float,
        thresholdDecibels: Float
    ) {
        self.id = id
        self.cameraID = cameraID
        self.timestamp = timestamp
        self.detectedAt = detectedAt
        self.decibels = decibels
        self.rmsLevel = rmsLevel
        self.thresholdDecibels = thresholdDecibels
    }

    /// Normalized confidence in `[0.0, 1.0]` derived from how far `decibels` exceeds `thresholdDecibels`.
    public var normalizedConfidence: Double {
        let excess = Double(decibels - thresholdDecibels)
        if excess <= 0 {
            return 0.5
        }
        return min(1.0, 0.5 + excess / 30.0)
    }

    /// Converts this audio alarm into a persistable `CameraEvent`.
    public func toCameraEvent(cameraName: String) -> CameraEvent {
        CameraEvent(
            cameraID: cameraID,
            cameraName: cameraName,
            kind: .sound,
            source: .local,
            timestamp: detectedAt,
            confidence: normalizedConfidence
        )
    }
}

/// Monitors incoming `AudioPCMFrame` decibels and RMS levels against a configurable dBFS threshold
/// with debounce and cooldown windows for baby-monitor and sound alerts.
public actor AudioAlarmDetector {
    public private(set) var configuration: AudioAlarmConfiguration

    private var loudStartByCamera: [UUID: TimeInterval] = [:]
    private var lastAlarmByCamera: [UUID: TimeInterval] = [:]

    public init(configuration: AudioAlarmConfiguration = .default) {
        self.configuration = configuration
    }

    public func updateConfiguration(_ newConfiguration: AudioAlarmConfiguration) {
        configuration = newConfiguration
    }

    public func reset(for cameraID: UUID? = nil) {
        if let cameraID {
            loudStartByCamera.removeValue(forKey: cameraID)
            lastAlarmByCamera.removeValue(forKey: cameraID)
        } else {
            loudStartByCamera.removeAll()
            lastAlarmByCamera.removeAll()
        }
    }

    /// Evaluates a single `AudioPCMFrame` and returns an `AudioAlarmEvent` if threshold, debounce,
    /// and cooldown conditions are all satisfied.
    public func process(frame: AudioPCMFrame, now: Date = Date()) -> AudioAlarmEvent? {
        guard configuration.enabled else {
            return nil
        }

        let exceedsDB = !frame.decibels.isNaN && frame.decibels >= configuration.thresholdDecibels
        let exceedsRMS: Bool
        if let minRMS = configuration.minimumRMSLevel {
            exceedsRMS = !frame.rmsLevel.isNaN && frame.rmsLevel >= minRMS
        } else {
            exceedsRMS = true
        }

        guard exceedsDB && exceedsRMS else {
            loudStartByCamera.removeValue(forKey: frame.cameraID)
            return nil
        }

        // Handle non-monotonic timestamp resets cleanly.
        if let previousStart = loudStartByCamera[frame.cameraID], frame.timestamp < previousStart {
            loudStartByCamera[frame.cameraID] = frame.timestamp
        }

        let loudStart = loudStartByCamera[frame.cameraID] ?? frame.timestamp
        if loudStartByCamera[frame.cameraID] == nil {
            loudStartByCamera[frame.cameraID] = loudStart
        }

        let sustainedDuration = frame.timestamp - loudStart
        guard sustainedDuration >= configuration.debounceDuration else {
            return nil
        }

        if let lastAlarm = lastAlarmByCamera[frame.cameraID],
           frame.timestamp >= lastAlarm,
           (frame.timestamp - lastAlarm) < configuration.cooldownSeconds {
            return nil
        }

        lastAlarmByCamera[frame.cameraID] = frame.timestamp
        loudStartByCamera.removeValue(forKey: frame.cameraID)

        return AudioAlarmEvent(
            cameraID: frame.cameraID,
            timestamp: frame.timestamp,
            detectedAt: now,
            decibels: frame.decibels,
            rmsLevel: frame.rmsLevel,
            thresholdDecibels: configuration.thresholdDecibels
        )
    }
}
