import Foundation
import IPCamsCore

/// Represents an ONVIF device discovered on the LAN via WS-Discovery (`ProbeMatches`).
public struct ONVIFDiscoveredDevice: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { endpointReference }

    public let endpointReference: String
    public let xAddrs: [URL]
    public let types: [String]
    public let scopes: [String]
    public let metadataVersion: Int?
    public let hardware: String?
    public let name: String?
    public let manufacturer: String?
    public let location: String?

    public init(
        endpointReference: String,
        xAddrs: [URL],
        types: [String] = [],
        scopes: [String] = [],
        metadataVersion: Int? = nil,
        hardware: String? = nil,
        name: String? = nil,
        manufacturer: String? = nil,
        location: String? = nil
    ) {
        self.endpointReference = endpointReference
        self.xAddrs = xAddrs
        self.types = types
        self.scopes = scopes
        self.metadataVersion = metadataVersion
        self.hardware = hardware
        self.name = name
        self.manufacturer = manufacturer
        self.location = location
    }

    /// Preferred service URL (prefers HTTP/HTTPS with IPv4 host over link-local/IPv6 if multiple XAddrs exist).
    public var primaryServiceURL: URL? {
        if let ipv4HTTP = xAddrs.first(where: { url in
            guard let host = url.host, (url.scheme == "http" || url.scheme == "https") else { return false }
            return !host.contains(":")
        }) {
            return ipv4HTTP
        }
        return xAddrs.first
    }

    public var host: String? {
        primaryServiceURL?.host
    }

    public var port: Int? {
        guard let url = primaryServiceURL else { return nil }
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }
}

/// ONVIF service endpoint URLs returned by `GetCapabilities` (and `GetServices`).
public struct ONVIFCapabilities: Sendable, Equatable {
    public let deviceXAddr: URL?
    public let mediaXAddr: URL?
    public let media2XAddr: URL?
    public let ptzXAddr: URL?
    public let imagingXAddr: URL?
    public let eventsXAddr: URL?
    public let recordingXAddr: URL?
    public let replayXAddr: URL?
    public let searchXAddr: URL?

    public init(
        deviceXAddr: URL? = nil,
        mediaXAddr: URL? = nil,
        media2XAddr: URL? = nil,
        ptzXAddr: URL? = nil,
        imagingXAddr: URL? = nil,
        eventsXAddr: URL? = nil,
        recordingXAddr: URL? = nil,
        replayXAddr: URL? = nil,
        searchXAddr: URL? = nil
    ) {
        self.deviceXAddr = deviceXAddr
        self.mediaXAddr = mediaXAddr
        self.media2XAddr = media2XAddr
        self.ptzXAddr = ptzXAddr
        self.imagingXAddr = imagingXAddr
        self.eventsXAddr = eventsXAddr
        self.recordingXAddr = recordingXAddr
        self.replayXAddr = replayXAddr
        self.searchXAddr = searchXAddr
    }
}

/// Device metadata returned by ONVIF `tds:GetDeviceInformation`.
public struct ONVIFDeviceInformation: Sendable, Equatable {
    public let manufacturer: String
    public let model: String
    public let firmwareVersion: String
    public let serialNumber: String
    public let hardwareId: String

    public init(
        manufacturer: String = "",
        model: String = "",
        firmwareVersion: String = "",
        serialNumber: String = "",
        hardwareId: String = ""
    ) {
        self.manufacturer = manufacturer
        self.model = model
        self.firmwareVersion = firmwareVersion
        self.serialNumber = serialNumber
        self.hardwareId = hardwareId
    }
}

/// Video codec reported inside an ONVIF Media Profile.
public enum ONVIFVideoEncoding: Sendable, Equatable, Hashable {
    case h264
    case h265
    case mpeg4
    case jpeg
    case unknown(String)

    public init(rawString: String) {
        switch rawString.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "H264", "H.264":
            self = .h264
        case "H265", "H.265", "HEVC":
            self = .h265
        case "MPEG4", "MP4V-ES":
            self = .mpeg4
        case "JPEG", "MJPEG":
            self = .jpeg
        default:
            self = .unknown(rawString)
        }
    }
}

/// ONVIF Profile S media profile descriptor.
public struct ONVIFProfile: Sendable, Equatable, Identifiable {
    public var id: String { token }

    public let token: String
    public let name: String
    public let videoEncoding: ONVIFVideoEncoding?
    public let width: Int?
    public let height: Int?
    public let frameRateLimit: Int?
    public let bitrateLimit: Int?
    public let ptzNodeToken: String?
    public let videoSourceToken: String?
    public let hasAudio: Bool

    public init(
        token: String,
        name: String,
        videoEncoding: ONVIFVideoEncoding? = nil,
        width: Int? = nil,
        height: Int? = nil,
        frameRateLimit: Int? = nil,
        bitrateLimit: Int? = nil,
        ptzNodeToken: String? = nil,
        videoSourceToken: String? = nil,
        hasAudio: Bool = false
    ) {
        self.token = token
        self.name = name
        self.videoEncoding = videoEncoding
        self.width = width
        self.height = height
        self.frameRateLimit = frameRateLimit
        self.bitrateLimit = bitrateLimit
        self.ptzNodeToken = ptzNodeToken
        self.videoSourceToken = videoSourceToken
        self.hasAudio = hasAudio
    }
}

/// Stream transport selection for ONVIF `GetStreamUri` and `GetReplayUri`.
public enum ONVIFStreamTransport: String, Sendable, Equatable, CaseIterable {
    case rtspOverTCP
    case rtspOverUDP
    case http

    public var soapProtocolName: String {
        switch self {
        case .rtspOverTCP, .rtspOverUDP:
            return "RTSP"
        case .http:
            return "HTTP"
        }
    }

    public var soapTransportProtocol: String {
        switch self {
        case .rtspOverTCP:
            return "TCP"
        case .rtspOverUDP:
            return "UDP"
        case .http:
            return "HTTP"
        }
    }
}

/// Media/Snapshot/Replay URI response payload.
public struct ONVIFMediaURI: Sendable, Equatable {
    public let uri: URL
    public let invalidAfterConnect: Bool
    public let invalidAfterReboot: Bool
    public let timeout: String?

    public init(
        uri: URL,
        invalidAfterConnect: Bool = false,
        invalidAfterReboot: Bool = false,
        timeout: String? = nil
    ) {
        self.uri = uri
        self.invalidAfterConnect = invalidAfterConnect
        self.invalidAfterReboot = invalidAfterReboot
        self.timeout = timeout
    }
}

/// ONVIF PTZ preset entry.
public struct ONVIFPTZPreset: Sendable, Equatable, Identifiable {
    public var id: String { token }

    public let token: String
    public let name: String?

    public init(token: String, name: String? = nil) {
        self.token = token
        self.name = name
    }
}

/// ONVIF Imaging configuration values.
public struct ONVIFImagingSettings: Sendable, Equatable {
    public let brightness: Double?
    public let contrast: Double?
    public let colorSaturation: Double?
    public let sharpness: Double?
    public let irCutFilter: String?

    public init(
        brightness: Double? = nil,
        contrast: Double? = nil,
        colorSaturation: Double? = nil,
        sharpness: Double? = nil,
        irCutFilter: String? = nil
    ) {
        self.brightness = brightness
        self.contrast = contrast
        self.colorSaturation = colorSaturation
        self.sharpness = sharpness
        self.irCutFilter = irCutFilter
    }
}

/// ONVIF Profile G recording track metadata.
public struct ONVIFRecordingTrack: Sendable, Equatable {
    public let trackToken: String
    public let trackType: String?
    public let description: String?

    public init(trackToken: String, trackType: String? = nil, description: String? = nil) {
        self.trackToken = trackToken
        self.trackType = trackType
        self.description = description
    }
}

/// ONVIF Profile G recording search result item.
public struct ONVIFRecordingSummary: Sendable, Equatable, Identifiable {
    public var id: String { recordingToken }

    public let recordingToken: String
    public let sourceId: String?
    public let earliestRecording: Date?
    public let latestRecording: Date?
    public let content: String?
    public let tracks: [ONVIFRecordingTrack]
    public let eventSource: EventSource

    public init(
        recordingToken: String,
        sourceId: String? = nil,
        earliestRecording: Date? = nil,
        latestRecording: Date? = nil,
        content: String? = nil,
        tracks: [ONVIFRecordingTrack] = [],
        eventSource: EventSource = .onvifProfileG
    ) {
        self.recordingToken = recordingToken
        self.sourceId = sourceId
        self.earliestRecording = earliestRecording
        self.latestRecording = latestRecording
        self.content = content
        self.tracks = tracks
        self.eventSource = eventSource
    }
}

/// Errors surfaced by ONVIF discovery and SOAP operations.
public enum ONVIFError: Error, Sendable, Equatable {
    case invalidURL(String)
    case networkError(String)
    case httpError(statusCode: Int, body: String?)
    case soapFault(code: String?, subcode: String?, reason: String?)
    case xmlParseError(String)
    case missingServiceEndpoint(String)
    case socketError(errno: Int32, message: String)
    case unauthorized
}
