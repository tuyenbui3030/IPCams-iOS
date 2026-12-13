import Foundation

/// High-level media category parsed from an SDP `m=` section.
public enum SDPMediaKind: String, Sendable, Equatable, Hashable {
    case video
    case audio
    case application
    case unknown
}

/// Parsed SDP media track (`m=` section and associated `a=` attributes).
public struct SDPTrack: Sendable, Equatable {
    public let kind: SDPMediaKind
    public let mediaType: String
    public let port: Int
    public let transportProtocol: String
    public let payloadType: Int
    public let encodingName: String
    public let clockRate: Int
    public let channelCount: Int
    public let controlURI: String?
    public let connectionAddress: String?
    public let videoCodec: VideoCodecType?
    public let audioCodec: AudioCodecType?
    public let isONVIFMetadata: Bool
    public let fmtpParameters: [String: String]
    public let spropVPS: Data?
    public let spropSPS: Data?
    public let spropPPS: Data?
    public let aacConfig: Data?
    public let aacSizeLength: Int
    public let aacIndexLength: Int
    public let aacIndexDeltaLength: Int
    public let width: Int?
    public let height: Int?
    public let frameRate: Double?

    public init(
        kind: SDPMediaKind,
        mediaType: String,
        port: Int,
        transportProtocol: String,
        payloadType: Int,
        encodingName: String,
        clockRate: Int,
        channelCount: Int = 1,
        controlURI: String? = nil,
        connectionAddress: String? = nil,
        videoCodec: VideoCodecType? = nil,
        audioCodec: AudioCodecType? = nil,
        isONVIFMetadata: Bool = false,
        fmtpParameters: [String: String] = [:],
        spropVPS: Data? = nil,
        spropSPS: Data? = nil,
        spropPPS: Data? = nil,
        aacConfig: Data? = nil,
        aacSizeLength: Int = 13,
        aacIndexLength: Int = 3,
        aacIndexDeltaLength: Int = 3,
        width: Int? = nil,
        height: Int? = nil,
        frameRate: Double? = nil
    ) {
        self.kind = kind
        self.mediaType = mediaType
        self.port = port
        self.transportProtocol = transportProtocol
        self.payloadType = payloadType
        self.encodingName = encodingName
        self.clockRate = clockRate
        self.channelCount = channelCount
        self.controlURI = controlURI
        self.connectionAddress = connectionAddress
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.isONVIFMetadata = isONVIFMetadata
        self.fmtpParameters = fmtpParameters
        self.spropVPS = spropVPS
        self.spropSPS = spropSPS
        self.spropPPS = spropPPS
        self.aacConfig = aacConfig
        self.aacSizeLength = aacSizeLength
        self.aacIndexLength = aacIndexLength
        self.aacIndexDeltaLength = aacIndexDeltaLength
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }

    /// Resolves this track's RTSP `SETUP` URI relative to the session's `Content-Base` / `DESCRIBE` URI.
    public func resolvedControlURL(baseURL: URL) -> URL {
        guard let controlURI, !controlURI.isEmpty else {
            return baseURL
        }
        if controlURI == "*" {
            return baseURL
        }
        if controlURI.lowercased().hasPrefix("rtsp://") || controlURI.lowercased().hasPrefix("rtsps://") {
            return URL(string: controlURI) ?? baseURL
        }
        let baseString = baseURL.absoluteString
        if controlURI.hasPrefix("/") {
            var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            components?.path = controlURI
            components?.query = nil
            return components?.url ?? baseURL
        }
        let separator = baseString.hasSuffix("/") ? "" : "/"
        return URL(string: baseString + separator + controlURI) ?? baseURL
    }
}

/// Parsed SDP session description containing video, audio, and ONVIF metadata tracks.
public struct SDPSessionDescription: Sendable, Equatable {
    public let sessionName: String?
    public let connectionAddress: String?
    public let baseControlURI: String?
    public let tracks: [SDPTrack]

    public var videoTrack: SDPTrack? {
        tracks.first { $0.kind == .video && ($0.videoCodec ?? .unknown) != .unknown } ?? tracks.first { $0.kind == .video }
    }

    public var audioTrack: SDPTrack? {
        tracks.first { $0.kind == .audio && ($0.audioCodec ?? .unknown) != .unknown } ?? tracks.first { $0.kind == .audio }
    }

    public var metadataTrack: SDPTrack? {
        tracks.first { $0.isONVIFMetadata }
    }

    public init(
        sessionName: String? = nil,
        connectionAddress: String? = nil,
        baseControlURI: String? = nil,
        tracks: [SDPTrack] = []
    ) {
        self.sessionName = sessionName
        self.connectionAddress = connectionAddress
        self.baseControlURI = baseControlURI
        self.tracks = tracks
    }
}

/// Pure-Swift RFC 4566 SDP parser supporting H.264, H.265, AV1, AAC, Opus, G.711, and ONVIF metadata.
public enum SDPParser: Sendable {
    private struct RawMediaSection {
        var mediaType: String
        var port: Int
        var transportProtocol: String
        var payloadTypes: [Int]
        var controlURI: String?
        var connectionAddress: String?
        var rtpmap: [Int: (encoding: String, clockRate: Int, channels: Int)] = [:]
        var fmtp: [Int: [String: String]] = [:]
        var frameSize: [Int: (width: Int, height: Int)] = [:]
        var dimensions: (width: Int, height: Int)?
        var frameRate: Double?
    }

    public static func parse(_ sdp: String) -> SDPSessionDescription {
        let lines = sdp
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespaces) }

        var sessionName: String?
        var sessionConnection: String?
        var sessionControl: String?
        var sections: [RawMediaSection] = []
        var currentSection: RawMediaSection?

        for line in lines {
            guard line.count >= 2, line[line.index(after: line.startIndex)] == "=" else {
                continue
            }
            let typeChar = line[line.startIndex]
            let value = String(line.dropFirst(2))

            switch typeChar {
            case "s":
                if currentSection == nil {
                    sessionName = value
                }
            case "c":
                let addr = parseConnectionAddress(value)
                if currentSection == nil {
                    sessionConnection = addr
                } else {
                    currentSection?.connectionAddress = addr
                }
            case "m":
                if let finished = currentSection {
                    sections.append(finished)
                }
                currentSection = parseMediaLine(value)
            case "a":
                if currentSection == nil {
                    if value.lowercased().hasPrefix("control:") {
                        sessionControl = String(value.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                    }
                } else {
                    applyAttribute(value, to: &currentSection!)
                }
            default:
                break
            }
        }

        if let finished = currentSection {
            sections.append(finished)
        }

        let tracks = sections.compactMap { section -> SDPTrack? in
            buildTrack(from: section, sessionConnection: sessionConnection)
        }

        return SDPSessionDescription(
            sessionName: sessionName,
            connectionAddress: sessionConnection,
            baseControlURI: sessionControl,
            tracks: tracks
        )
    }

    // MARK: - Line Parsers

    private static func parseConnectionAddress(_ value: String) -> String? {
        // e.g. "IN IP4 239.255.1.1/64" or "IN IP4 192.168.1.10"
        let parts = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 3 else { return nil }
        let rawAddr = String(parts[2])
        if let slashIdx = rawAddr.firstIndex(of: "/") {
            return String(rawAddr[..<slashIdx])
        }
        return rawAddr
    }

    private static func parseMediaLine(_ value: String) -> RawMediaSection? {
        // e.g. "video 0 RTP/AVP 96 97"
        let parts = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard parts.count >= 4 else { return nil }
        let mediaType = parts[0].lowercased()
        let portStr = parts[1].split(separator: "/").first.map(String.init) ?? parts[1]
        let port = Int(portStr) ?? 0
        let proto = parts[2]
        let payloadTypes = parts.dropFirst(3).compactMap { Int($0) }
        return RawMediaSection(
            mediaType: mediaType,
            port: port,
            transportProtocol: proto,
            payloadTypes: payloadTypes
        )
    }

    private static func applyAttribute(_ attr: String, to section: inout RawMediaSection) {
        let lower = attr.lowercased()
        if lower.hasPrefix("control:") {
            section.controlURI = String(attr.dropFirst(8)).trimmingCharacters(in: .whitespaces)
        } else if lower.hasPrefix("rtpmap:") {
            let rest = String(attr.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            if let (pt, encoding, clock, channels) = parseRtpmap(rest) {
                section.rtpmap[pt] = (encoding, clock, channels)
            }
        } else if lower.hasPrefix("fmtp:") {
            let rest = String(attr.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if let (pt, params) = parseFmtp(rest) {
                section.fmtp[pt, default: [:]].merge(params) { _, new in new }
            }
        } else if lower.hasPrefix("framerate:") {
            let rest = String(attr.dropFirst(10)).trimmingCharacters(in: .whitespaces)
            section.frameRate = Double(rest)
        } else if lower.hasPrefix("framesize:") {
            let rest = String(attr.dropFirst(10)).trimmingCharacters(in: .whitespaces)
            let parts = rest.split(separator: " ", maxSplits: 1)
            if parts.count == 2, let pt = Int(parts[0]) {
                let dims = parts[1].split(separator: "-")
                if dims.count == 2, let w = Int(dims[0]), let h = Int(dims[1]) {
                    section.frameSize[pt] = (w, h)
                }
            }
        } else if lower.hasPrefix("x-dimensions:") {
            let rest = String(attr.dropFirst(13)).trimmingCharacters(in: .whitespaces)
            let dims = rest.split(separator: ",")
            if dims.count == 2, let w = Int(dims[0].trimmingCharacters(in: .whitespaces)),
               let h = Int(dims[1].trimmingCharacters(in: .whitespaces)) {
                section.dimensions = (w, h)
            }
        }
    }

    private static func parseRtpmap(_ text: String) -> (Int, String, Int, Int)? {
        // "<pt> <encoding>/<clock>[/<channels>]"
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, let pt = Int(parts[0]) else { return nil }
        let codecParts = parts[1].split(separator: "/")
        guard codecParts.count >= 2 else { return nil }
        let encoding = String(codecParts[0])
        let clock = Int(codecParts[1]) ?? 90000
        let channels = codecParts.count >= 3 ? (Int(codecParts[2]) ?? 1) : 1
        return (pt, encoding, clock, max(1, channels))
    }

    private static func parseFmtp(_ text: String) -> (Int, [String: String])? {
        // "<pt> param1=val1; param2=val2"
        guard let spaceIdx = text.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return nil
        }
        let ptStr = String(text[..<spaceIdx])
        guard let pt = Int(ptStr) else { return nil }
        let paramText = String(text[text.index(after: spaceIdx)...])
        var params: [String: String] = [:]

        for rawPair in paramText.split(separator: ";") {
            let pair = rawPair.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pair.isEmpty else { continue }
            if let eqIdx = pair.firstIndex(of: "=") {
                let key = String(pair[..<eqIdx]).trimmingCharacters(in: .whitespaces).lowercased()
                let val = String(pair[pair.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                if !key.isEmpty {
                    params[key] = val
                }
            } else {
                params[pair.lowercased()] = ""
            }
        }
        return (pt, params)
    }

    private static func buildTrack(from section: RawMediaSection, sessionConnection: String?) -> SDPTrack? {
        let kind: SDPMediaKind
        switch section.mediaType {
        case "video": kind = .video
        case "audio": kind = .audio
        case "application": kind = .application
        default: kind = .unknown
        }

        // Choose preferred payload type: one with a known codec in rtpmap, or first static/listed PT.
        let chosenPT = choosePreferredPayloadType(section: section, kind: kind) ?? section.payloadTypes.first ?? 0
        let mapEntry = section.rtpmap[chosenPT]
        let fmtp = section.fmtp[chosenPT] ?? [:]

        let encodingName: String
        let clockRate: Int
        let channels: Int

        if let mapEntry {
            encodingName = mapEntry.encoding.uppercased()
            clockRate = mapEntry.clockRate
            channels = mapEntry.channels
        } else {
            // Static RTP payload types (RFC 3551)
            switch chosenPT {
            case 0:
                encodingName = "PCMU"
                clockRate = 8000
                channels = 1
            case 8:
                encodingName = "PCMA"
                clockRate = 8000
                channels = 1
            case 26:
                encodingName = "JPEG"
                clockRate = 90000
                channels = 1
            default:
                encodingName = "UNKNOWN"
                clockRate = kind == .audio ? 8000 : 90000
                channels = 1
            }
        }

        let videoCodec = kind == .video ? mapVideoCodec(encodingName) : nil
        let audioCodec = kind == .audio ? mapAudioCodec(encodingName) : nil
        let isONVIFMetadata = (kind == .application && encodingName.contains("VND.ONVIF.METADATA"))

        var spropVPS: Data?
        var spropSPS: Data?
        var spropPPS: Data?

        if videoCodec == .h264, let sprop = fmtp["sprop-parameter-sets"] {
            let parts = sprop.split(separator: ",").map(String.init)
            if parts.count >= 1 {
                spropSPS = Data(base64Encoded: parts[0].trimmingCharacters(in: .whitespaces))
            }
            if parts.count >= 2 {
                spropPPS = Data(base64Encoded: parts[1].trimmingCharacters(in: .whitespaces))
            }
        } else if videoCodec == .h265 {
            if let vpsB64 = fmtp["sprop-vps"] {
                spropVPS = Data(base64Encoded: vpsB64.trimmingCharacters(in: .whitespaces))
            }
            if let spsB64 = fmtp["sprop-sps"] {
                spropSPS = Data(base64Encoded: spsB64.trimmingCharacters(in: .whitespaces))
            }
            if let ppsB64 = fmtp["sprop-pps"] {
                spropPPS = Data(base64Encoded: ppsB64.trimmingCharacters(in: .whitespaces))
            }
        }

        let aacConfig = fmtp["config"].flatMap { parseHexData($0) }
        let aacSizeLength = fmtp["sizelength"].flatMap(Int.init) ?? 13
        let aacIndexLength = fmtp["indexlength"].flatMap(Int.init) ?? 3
        let aacIndexDeltaLength = fmtp["indexdeltalength"].flatMap(Int.init) ?? 3

        let dims = section.frameSize[chosenPT] ?? section.dimensions

        return SDPTrack(
            kind: kind,
            mediaType: section.mediaType,
            port: section.port,
            transportProtocol: section.transportProtocol,
            payloadType: chosenPT,
            encodingName: encodingName,
            clockRate: clockRate,
            channelCount: channels,
            controlURI: section.controlURI,
            connectionAddress: section.connectionAddress ?? sessionConnection,
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            isONVIFMetadata: isONVIFMetadata,
            fmtpParameters: fmtp,
            spropVPS: spropVPS,
            spropSPS: spropSPS,
            spropPPS: spropPPS,
            aacConfig: aacConfig,
            aacSizeLength: aacSizeLength,
            aacIndexLength: aacIndexLength,
            aacIndexDeltaLength: aacIndexDeltaLength,
            width: dims?.width,
            height: dims?.height,
            frameRate: section.frameRate
        )
    }

    private static func choosePreferredPayloadType(section: RawMediaSection, kind: SDPMediaKind) -> Int? {
        for pt in section.payloadTypes {
            if let entry = section.rtpmap[pt] {
                let enc = entry.encoding.uppercased()
                if kind == .video && mapVideoCodec(enc) != .unknown {
                    return pt
                }
                if kind == .audio && mapAudioCodec(enc) != .unknown {
                    return pt
                }
                if kind == .application && enc.contains("VND.ONVIF.METADATA") {
                    return pt
                }
            } else if kind == .audio && (pt == 0 || pt == 8) {
                return pt
            } else if kind == .video && pt == 26 {
                return pt
            }
        }
        return section.payloadTypes.first
    }

    private static func mapVideoCodec(_ encoding: String) -> VideoCodecType {
        switch encoding.uppercased() {
        case "H264", "AVC":
            return .h264
        case "H265", "HEVC":
            return .h265
        case "AV1", "AV1X":
            return .av1
        case "JPEG", "MJPEG":
            return .mjpeg
        default:
            return .unknown
        }
    }

    private static func mapAudioCodec(_ encoding: String) -> AudioCodecType {
        switch encoding.uppercased() {
        case "MPEG4-GENERIC", "MP4A-LATM", "AAC":
            return .aac
        case "OPUS":
            return .opus
        case "PCMU":
            return .g711uLaw
        case "PCMA":
            return .g711aLaw
        case "L16", "L8", "PCM":
            return .pcm
        default:
            return .unknown
        }
    }

    public static func parseHexData(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
        var data = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}
