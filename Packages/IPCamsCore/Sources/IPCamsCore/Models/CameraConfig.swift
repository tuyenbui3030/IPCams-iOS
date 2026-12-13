import Foundation

/// Supported camera transport and streaming protocols.
public enum CameraProtocol: String, Codable, Sendable, CaseIterable, Hashable {
    case snapshotJPEG
    case mjpegPush
    case httpVideo
    case rtspTCP
    case rtspUDP
    case rtspMulticast
    case proprietary
    case p2p
    case cloud
    case auto
}

/// Preferred stream profile selection for live viewing.
public enum StreamProfile: String, Codable, Sendable, CaseIterable, Hashable {
    case auto
    case main
    case sub
}

/// TLS certificate validation policy for HTTPS/RTSPS connections.
public enum TLSPolicy: String, Codable, Sendable, CaseIterable, Hashable {
    case modernStrict
    case allowSelfSigned
    case legacy
}

/// HTTP/RTSP authentication mechanism.
public enum AuthMethod: String, Codable, Sendable, CaseIterable, Hashable {
    case auto
    case digest
    case basic
    case none
}

/// Bitmask of upload/storage destinations for recorded clips and events.
public struct UploadDestinationMask: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let local = UploadDestinationMask(rawValue: 1 << 0)
    public static let cloud = UploadDestinationMask(rawValue: 1 << 1)
    public static let ftp = UploadDestinationMask(rawValue: 1 << 2)
    public static let telegram = UploadDestinationMask(rawValue: 1 << 3)
    public static let webhook = UploadDestinationMask(rawValue: 1 << 4)

    public static let all: UploadDestinationMask = [.local, .cloud, .ftp, .telegram, .webhook]
}

/// Network address and endpoint path for reaching a camera on LAN or remotely.
public struct NetworkEndpoint: Codable, Sendable, Equatable, Hashable {
    public var host: String
    public var port: Int
    public var path: String
    public var useTLS: Bool

    public init(
        host: String,
        port: Int = 554,
        path: String = "",
        useTLS: Bool = false
    ) {
        self.host = host
        self.port = port
        self.path = path
        self.useTLS = useTLS
    }

    /// Builds a URL string using the provided scheme (or `https`/`http` if omitted).
    public func formattedAddress(scheme: String? = nil) -> String {
        let resolvedScheme = scheme ?? (useTLS ? "https" : "http")
        let normalizedPath: String
        if path.isEmpty || path.hasPrefix("/") {
            normalizedPath = path
        } else {
            normalizedPath = "/\(path)"
        }
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(resolvedScheme)://\(formattedHost):\(port)\(normalizedPath)"
    }
}

/// Saved PTZ camera position preset (typically 1...8).
public struct PTZPreset: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: Int
    public var name: String

    public init(id: Int, name: String) {
        self.id = id
        self.name = name
    }
}

/// Pan-Tilt-Zoom capabilities and axis inversion options.
public struct PTZSettings: Codable, Sendable, Equatable, Hashable {
    public var supported: Bool
    public var presets: [PTZPreset]
    public var invertPan: Bool
    public var invertTilt: Bool

    public init(
        supported: Bool = false,
        presets: [PTZPreset] = [],
        invertPan: Bool = false,
        invertTilt: Bool = false
    ) {
        self.supported = supported
        self.presets = presets
        self.invertPan = invertPan
        self.invertTilt = invertTilt
    }
}

/// Motion detection configuration including 16x9 detection zone bitmask.
public struct MotionSettings: Codable, Sendable, Equatable, Hashable {
    public static let gridColumns = 16
    public static let gridRows = 9
    public static let totalGridCells = gridColumns * gridRows
    public static let gridMaskHexLength = totalGridCells / 4

    /// 144-bit hex bitmask with all 16x9 cells enabled.
    public static let allEnabledGridMaskHex = String(repeating: "F", count: gridMaskHexLength)
    /// 144-bit hex bitmask with all 16x9 cells disabled.
    public static let allDisabledGridMaskHex = String(repeating: "0", count: gridMaskHexLength)

    public var enabled: Bool
    public var sensitivity: Double
    public var gridMaskHex: String
    public var onCameraMotion: Bool
    public var autoZoomTrack: Bool

    public init(
        enabled: Bool = false,
        sensitivity: Double = 0.5,
        gridMaskHex: String = MotionSettings.allEnabledGridMaskHex,
        onCameraMotion: Bool = false,
        autoZoomTrack: Bool = false
    ) {
        self.enabled = enabled
        self.sensitivity = min(max(sensitivity, 0.0), 1.0)
        self.gridMaskHex = MotionSettings.normalizedGridMaskHex(gridMaskHex)
        self.onCameraMotion = onCameraMotion
        self.autoZoomTrack = autoZoomTrack
    }

    /// Normalizes a hex string to exactly 36 uppercase hex characters (144 bits = 16x9 grid).
    public static func normalizedGridMaskHex(_ hex: String) -> String {
        let filtered = hex.uppercased().filter { $0.isHexDigit }
        if filtered.count == gridMaskHexLength {
            return filtered
        }
        if filtered.count > gridMaskHexLength {
            return String(filtered.prefix(gridMaskHexLength))
        }
        let padding = String(repeating: "0", count: gridMaskHexLength - filtered.count)
        return filtered + padding
    }

    /// Decodes a 16x9 hex mask into a 9-row by 16-column boolean grid (`[row][column]`).
    public static func decodeGridMask(_ hex: String) -> [[Bool]] {
        let normalized = normalizedGridMaskHex(hex)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(totalGridCells / 8)

        var index = normalized.startIndex
        while index < normalized.endIndex {
            let nextIndex = normalized.index(index, offsetBy: 2)
            let byteSlice = normalized[index..<nextIndex]
            bytes.append(UInt8(byteSlice, radix: 16) ?? 0)
            index = nextIndex
        }

        var matrix = Array(
            repeating: Array(repeating: false, count: gridColumns),
            count: gridRows
        )
        for row in 0..<gridRows {
            for col in 0..<gridColumns {
                let bitIndex = row * gridColumns + col
                let byteIndex = bitIndex / 8
                let bitOffset = 7 - (bitIndex % 8)
                if byteIndex < bytes.count {
                    matrix[row][col] = (bytes[byteIndex] & (1 << bitOffset)) != 0
                }
            }
        }
        return matrix
    }

    /// Encodes a 9-row by 16-column boolean grid (`[row][column]`) into a 36-character hex bitmask.
    public static func encodeGridMask(_ matrix: [[Bool]]) -> String {
        var bytes = [UInt8](repeating: 0, count: totalGridCells / 8)
        for row in 0..<min(matrix.count, gridRows) {
            for col in 0..<min(matrix[row].count, gridColumns) {
                if matrix[row][col] {
                    let bitIndex = row * gridColumns + col
                    let byteIndex = bitIndex / 8
                    let bitOffset = 7 - (bitIndex % 8)
                    bytes[byteIndex] |= (1 << bitOffset)
                }
            }
        }
        return bytes.map { String(format: "%02X", $0) }.joined()
    }

    /// Returns whether the cell at `(column, row)` is active in the 16x9 detection grid.
    public func isCellEnabled(column: Int, row: Int) -> Bool {
        guard (0..<Self.gridColumns).contains(column),
              (0..<Self.gridRows).contains(row) else {
            return false
        }
        let matrix = Self.decodeGridMask(gridMaskHex)
        return matrix[row][column]
    }

    /// Updates a single cell in the 16x9 detection grid.
    public mutating func setCell(column: Int, row: Int, enabled: Bool) {
        guard (0..<Self.gridColumns).contains(column),
              (0..<Self.gridRows).contains(row) else {
            return
        }
        var matrix = Self.decodeGridMask(gridMaskHex)
        matrix[row][column] = enabled
        gridMaskHex = Self.encodeGridMask(matrix)
    }

    /// Returns a copy with the specified 16x9 grid cell updated.
    public func settingCell(column: Int, row: Int, enabled: Bool) -> MotionSettings {
        var copy = self
        copy.setCell(column: column, row: row, enabled: enabled)
        return copy
    }

    /// Returns the number of active cells in the 16x9 detection grid.
    public var activeCellCount: Int {
        Self.decodeGridMask(gridMaskHex)
            .flatMap { $0 }
            .filter { $0 }
            .count
    }
}

/// On-device AI object detection preferences for a camera.
public struct AISettings: Codable, Sendable, Equatable, Hashable {
    public var enabled: Bool
    public var runOnlyOnMotion: Bool
    public var detectPerson: Bool
    public var detectPet: Bool
    public var detectVehicle: Bool
    public var detectFace: Bool
    public var confidenceThreshold: Double

    public init(
        enabled: Bool = false,
        runOnlyOnMotion: Bool = true,
        detectPerson: Bool = true,
        detectPet: Bool = false,
        detectVehicle: Bool = false,
        detectFace: Bool = false,
        confidenceThreshold: Double = 0.6
    ) {
        self.enabled = enabled
        self.runOnlyOnMotion = runOnlyOnMotion
        self.detectPerson = detectPerson
        self.detectPet = detectPet
        self.detectVehicle = detectVehicle
        self.detectFace = detectFace
        self.confidenceThreshold = min(max(confidenceThreshold, 0.0), 1.0)
    }
}

/// Per-camera recording, pre/post buffering, and upload destination settings.
public struct RecordingSettings: Codable, Sendable, Equatable, Hashable {
    public var enabled: Bool
    public var passthroughOnly: Bool
    public var burnTimestamp: Bool
    public var preRecordSeconds: Int
    public var postRecordSeconds: Int
    public var maxSegmentMinutes: Int
    public var maxSegmentMB: Int
    public var destinations: UploadDestinationMask

    public init(
        enabled: Bool = false,
        passthroughOnly: Bool = true,
        burnTimestamp: Bool = false,
        preRecordSeconds: Int = 5,
        postRecordSeconds: Int = 10,
        maxSegmentMinutes: Int = 15,
        maxSegmentMB: Int = 512,
        destinations: UploadDestinationMask = [.local]
    ) {
        self.enabled = enabled
        self.passthroughOnly = passthroughOnly
        self.burnTimestamp = burnTimestamp
        self.preRecordSeconds = max(0, preRecordSeconds)
        self.postRecordSeconds = max(0, postRecordSeconds)
        self.maxSegmentMinutes = max(1, maxSegmentMinutes)
        self.maxSegmentMB = max(1, maxSegmentMB)
        self.destinations = destinations
    }
}

/// Video orientation and scaling transformation applied during playback.
public struct VideoTransform: Codable, Sendable, Equatable, Hashable {
    public static let validRotationDegrees: Set<Int> = [0, 90, 180, 270]

    public var rotationDegrees: Int
    public var flipHorizontal: Bool
    public var flipVertical: Bool
    public var aspectFill: Bool

    public init(
        rotationDegrees: Int = 0,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        aspectFill: Bool = false
    ) {
        self.rotationDegrees = Self.normalizedRotation(rotationDegrees)
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.aspectFill = aspectFill
    }

    public static func normalizedRotation(_ degrees: Int) -> Int {
        let mod = ((degrees % 360) + 360) % 360
        let snapped = ((mod + 45) / 90 * 90) % 360
        return validRotationDegrees.contains(snapped) ? snapped : 0
    }
}

/// Complete configuration for a single IP camera.
public struct CameraConfig: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var vendorId: String?
    public var modelId: String?
    public var protocolMode: CameraProtocol
    public var streamProfile: StreamProfile
    public var authMethod: AuthMethod
    public var tlsPolicy: TLSPolicy
    public var homeEndpoint: NetworkEndpoint
    public var remoteEndpoint: NetworkEndpoint?
    public var homeWiFiSSIDs: [String]
    public var mainStreamPath: String
    public var subStreamPath: String?
    public var snapshotPath: String?
    public var username: String?
    public var credentialKeychainID: String?
    public var tags: [String]
    public var ptz: PTZSettings
    public var motion: MotionSettings
    public var ai: AISettings
    public var recording: RecordingSettings
    public var transform: VideoTransform
    public var audioEnabled: Bool
    public var twoWayAudioEnabled: Bool
    public var batteryPercent: Int?
    public var isEnabled: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        vendorId: String? = nil,
        modelId: String? = nil,
        protocolMode: CameraProtocol = .auto,
        streamProfile: StreamProfile = .auto,
        authMethod: AuthMethod = .auto,
        tlsPolicy: TLSPolicy = .modernStrict,
        homeEndpoint: NetworkEndpoint,
        remoteEndpoint: NetworkEndpoint? = nil,
        homeWiFiSSIDs: [String] = [],
        mainStreamPath: String = "",
        subStreamPath: String? = nil,
        snapshotPath: String? = nil,
        username: String? = nil,
        credentialKeychainID: String? = nil,
        tags: [String] = [],
        ptz: PTZSettings = PTZSettings(),
        motion: MotionSettings = MotionSettings(),
        ai: AISettings = AISettings(),
        recording: RecordingSettings = RecordingSettings(),
        transform: VideoTransform = VideoTransform(),
        audioEnabled: Bool = false,
        twoWayAudioEnabled: Bool = false,
        batteryPercent: Int? = nil,
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.vendorId = vendorId
        self.modelId = modelId
        self.protocolMode = protocolMode
        self.streamProfile = streamProfile
        self.authMethod = authMethod
        self.tlsPolicy = tlsPolicy
        self.homeEndpoint = homeEndpoint
        self.remoteEndpoint = remoteEndpoint
        self.homeWiFiSSIDs = homeWiFiSSIDs
        self.mainStreamPath = mainStreamPath
        self.subStreamPath = subStreamPath
        self.snapshotPath = snapshotPath
        self.username = username
        self.credentialKeychainID = credentialKeychainID
        self.tags = tags
        self.ptz = ptz
        self.motion = motion
        self.ai = ai
        self.recording = recording
        self.transform = transform
        self.audioEnabled = audioEnabled
        self.twoWayAudioEnabled = twoWayAudioEnabled
        self.batteryPercent = batteryPercent
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Selects either `homeEndpoint` or `remoteEndpoint` based on the active Wi-Fi SSID.
    public func effectiveEndpoint(currentSSID: String?, globalHomeSSIDs: [String] = []) -> NetworkEndpoint {
        guard let remoteEndpoint else {
            return homeEndpoint
        }
        let configuredSSIDs = homeWiFiSSIDs.isEmpty ? globalHomeSSIDs : homeWiFiSSIDs
        guard !configuredSSIDs.isEmpty, let currentSSID else {
            return homeEndpoint
        }
        return configuredSSIDs.contains(currentSSID) ? homeEndpoint : remoteEndpoint
    }
}
