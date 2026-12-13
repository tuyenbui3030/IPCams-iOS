import Foundation

/// Definition of a camera manufacturer and its supported model templates.
public struct VendorDefinition: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var displayName: String
    public var models: [CameraModelTemplate]

    public init(
        id: String,
        displayName: String? = nil,
        models: [CameraModelTemplate] = []
    ) {
        self.id = id
        self.displayName = displayName ?? id
        self.models = models
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case name
        case models
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try container.decode(String.self, forKey: .id)
        self.id = decodedID
        self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
            ?? container.decodeIfPresent(String.self, forKey: .name)
            ?? decodedID
        self.models = try container.decodeIfPresent([CameraModelTemplate].self, forKey: .models) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(models, forKey: .models)
    }
}

/// Declarative URL and command template for a camera model, supporting `basedOn` inheritance.
public struct CameraModelTemplate: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var displayName: String
    /// Optional parent template formatted as `"VendorID:ModelID"` or `"ModelID"` (same vendor).
    public var basedOn: String?
    public var defaultPort: Int?
    public var defaultProtocol: CameraProtocol?
    public var snap: String?
    public var snap2: String?
    public var push: String?
    public var push2: String?
    public var rtsp: String?
    public var rtsp2: String?
    public var ptzCommands: [String: String]
    public var imageAdjustCommands: [String: String]

    public init(
        id: String,
        displayName: String? = nil,
        basedOn: String? = nil,
        defaultPort: Int? = nil,
        defaultProtocol: CameraProtocol? = nil,
        snap: String? = nil,
        snap2: String? = nil,
        push: String? = nil,
        push2: String? = nil,
        rtsp: String? = nil,
        rtsp2: String? = nil,
        ptzCommands: [String: String] = [:],
        imageAdjustCommands: [String: String] = [:]
    ) {
        self.id = id
        self.displayName = displayName ?? id
        self.basedOn = basedOn
        self.defaultPort = defaultPort
        self.defaultProtocol = defaultProtocol
        self.snap = snap
        self.snap2 = snap2
        self.push = push
        self.push2 = push2
        self.rtsp = rtsp
        self.rtsp2 = rtsp2
        self.ptzCommands = ptzCommands
        self.imageAdjustCommands = imageAdjustCommands
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case name
        case basedOn
        case defaultPort
        case defaultProtocol
        case snap
        case Snap
        case snap2
        case Snap2
        case push
        case Push
        case push2
        case Push2
        case rtsp
        case RTSP
        case rtsp2
        case RTSP2
        case ptzCommands
        case imageAdjustCommands
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try container.decode(String.self, forKey: .id)
        self.id = decodedID
        self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
            ?? container.decodeIfPresent(String.self, forKey: .name)
            ?? decodedID
        self.basedOn = try container.decodeIfPresent(String.self, forKey: .basedOn)
        self.defaultPort = try container.decodeIfPresent(Int.self, forKey: .defaultPort)
        self.defaultProtocol = try container.decodeIfPresent(CameraProtocol.self, forKey: .defaultProtocol)
        self.snap = try container.decodeIfPresent(String.self, forKey: .snap)
            ?? container.decodeIfPresent(String.self, forKey: .Snap)
        self.snap2 = try container.decodeIfPresent(String.self, forKey: .snap2)
            ?? container.decodeIfPresent(String.self, forKey: .Snap2)
        self.push = try container.decodeIfPresent(String.self, forKey: .push)
            ?? container.decodeIfPresent(String.self, forKey: .Push)
        self.push2 = try container.decodeIfPresent(String.self, forKey: .push2)
            ?? container.decodeIfPresent(String.self, forKey: .Push2)
        self.rtsp = try container.decodeIfPresent(String.self, forKey: .rtsp)
            ?? container.decodeIfPresent(String.self, forKey: .RTSP)
        self.rtsp2 = try container.decodeIfPresent(String.self, forKey: .rtsp2)
            ?? container.decodeIfPresent(String.self, forKey: .RTSP2)
        self.ptzCommands = try container.decodeIfPresent([String: String].self, forKey: .ptzCommands) ?? [:]
        self.imageAdjustCommands = try container.decodeIfPresent([String: String].self, forKey: .imageAdjustCommands) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encodeIfPresent(basedOn, forKey: .basedOn)
        try container.encodeIfPresent(defaultPort, forKey: .defaultPort)
        try container.encodeIfPresent(defaultProtocol, forKey: .defaultProtocol)
        try container.encodeIfPresent(snap, forKey: .snap)
        try container.encodeIfPresent(snap2, forKey: .snap2)
        try container.encodeIfPresent(push, forKey: .push)
        try container.encodeIfPresent(push2, forKey: .push2)
        try container.encodeIfPresent(rtsp, forKey: .rtsp)
        try container.encodeIfPresent(rtsp2, forKey: .rtsp2)
        try container.encode(ptzCommands, forKey: .ptzCommands)
        try container.encode(imageAdjustCommands, forKey: .imageAdjustCommands)
    }

    /// Merges a child override on top of this parent template.
    public func merging(child: CameraModelTemplate) -> CameraModelTemplate {
        CameraModelTemplate(
            id: child.id,
            displayName: child.displayName,
            basedOn: child.basedOn,
            defaultPort: child.defaultPort ?? defaultPort,
            defaultProtocol: child.defaultProtocol ?? defaultProtocol,
            snap: child.snap ?? snap,
            snap2: child.snap2 ?? snap2,
            push: child.push ?? push,
            push2: child.push2 ?? push2,
            rtsp: child.rtsp ?? rtsp,
            rtsp2: child.rtsp2 ?? rtsp2,
            ptzCommands: ptzCommands.merging(child.ptzCommands) { _, new in new },
            imageAdjustCommands: imageAdjustCommands.merging(child.imageAdjustCommands) { _, new in new }
        )
    }
}

/// Values substituted into `%PLACEHOLDER%` tokens inside vendor URLs and commands.
public struct VendorPlaceholderValues: Sendable, Equatable {
    public var username: String?
    public var password: String?
    public var presetNumber: Int?
    public var channel: Int?
    public var value: String?
    public var token: String?
    public var host: String?
    public var port: Int?
    public var extra: [String: String]
    public var urlEncodeCredentials: Bool

    public init(
        username: String? = nil,
        password: String? = nil,
        presetNumber: Int? = nil,
        channel: Int? = nil,
        value: String? = nil,
        token: String? = nil,
        host: String? = nil,
        port: Int? = nil,
        extra: [String: String] = [:],
        urlEncodeCredentials: Bool = false
    ) {
        self.username = username
        self.password = password
        self.presetNumber = presetNumber
        self.channel = channel
        self.value = value
        self.token = token
        self.host = host
        self.port = port
        self.extra = extra
        self.urlEncodeCredentials = urlEncodeCredentials
    }
}
