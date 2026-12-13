import Foundation

/// Normalized rectangle in `[0.0, 1.0]` coordinate space.
public struct NormalizedRect: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public static let zero = NormalizedRect(x: 0, y: 0, width: 0, height: 0)
    public static let unit = NormalizedRect(x: 0, y: 0, width: 1, height: 1)

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var area: Double { max(0, width) * max(0, height) }

    /// Clamps origin and dimensions to `[0.0, 1.0]`.
    public var clamped: NormalizedRect {
        let clampedX = min(max(x, 0.0), 1.0)
        let clampedY = min(max(y, 0.0), 1.0)
        let clampedW = min(max(width, 0.0), 1.0 - clampedX)
        let clampedH = min(max(height, 0.0), 1.0 - clampedY)
        return NormalizedRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }

    public func intersects(_ other: NormalizedRect) -> Bool {
        minX < other.maxX && other.minX < maxX && minY < other.maxY && other.minY < maxY
    }
}

/// Classification of a recorded or detected camera event.
public enum EventKind: String, Codable, Sendable, CaseIterable, Hashable {
    case motion
    case person
    case pet
    case vehicle
    case face
    case sound
    case doorbell
    case manualRecording
    case system
}

/// Origin of a camera event.
public enum EventSource: String, Codable, Sendable, CaseIterable, Hashable {
    case local
    case onvifProfileG
    case sdCard
    case cloud
}

/// Recorded event item displayed in the Events List and Timeline.
public struct CameraEvent: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var cameraID: UUID
    public var cameraName: String
    public var kind: EventKind
    public var source: EventSource
    public var timestamp: Date
    public var durationSeconds: Double
    public var thumbnailPath: String?
    public var videoPath: String?
    public var remoteURI: String?
    public var confidence: Double?
    public var roiNormalized: NormalizedRect?
    public var isPinned: Bool
    public var uploadedDestinations: UploadDestinationMask

    public init(
        id: UUID = UUID(),
        cameraID: UUID,
        cameraName: String,
        kind: EventKind,
        source: EventSource = .local,
        timestamp: Date = Date(),
        durationSeconds: Double = 0,
        thumbnailPath: String? = nil,
        videoPath: String? = nil,
        remoteURI: String? = nil,
        confidence: Double? = nil,
        roiNormalized: NormalizedRect? = nil,
        isPinned: Bool = false,
        uploadedDestinations: UploadDestinationMask = []
    ) {
        self.id = id
        self.cameraID = cameraID
        self.cameraName = cameraName
        self.kind = kind
        self.source = source
        self.timestamp = timestamp
        self.durationSeconds = max(0, durationSeconds)
        self.thumbnailPath = thumbnailPath
        self.videoPath = videoPath
        self.remoteURI = remoteURI
        self.confidence = confidence.map { min(max($0, 0.0), 1.0) }
        self.roiNormalized = roiNormalized
        self.isPinned = isPinned
        self.uploadedDestinations = uploadedDestinations
    }
}
