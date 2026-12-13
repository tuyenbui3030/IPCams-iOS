import CryptoKit
import Foundation
import IPCamsCore
import Security

/// Pure-Swift SOAP 1.2 + WS-Security `UsernameToken` ONVIF client supporting
/// Profile S (Device/Media), PTZ, Imaging, and Profile G (Search/Replay).
public actor ONVIFClient {
    public let deviceServiceURL: URL
    public let username: String?
    public let password: String?
    public let authMethod: AuthMethod

    private let session: URLSession
    private let digestSession = DigestAuthSession()
    private var cachedCapabilities: ONVIFCapabilities?

    public init(
        deviceServiceURL: URL,
        username: String? = nil,
        password: String? = nil,
        tlsPolicy: TLSPolicy = .modernStrict,
        authMethod: AuthMethod = .auto,
        timeoutInterval: TimeInterval = 15,
        untrustedCertificateHandler: UntrustedCertificateHandler? = nil,
        session: URLSession? = nil
    ) {
        self.deviceServiceURL = deviceServiceURL
        self.username = username
        self.password = password
        self.authMethod = authMethod
        self.session = session ?? TLSPolicySessionDelegate.makeSession(
            policy: tlsPolicy,
            disableRedirects: false,
            timeoutIntervalForRequest: timeoutInterval,
            timeoutIntervalForResource: timeoutInterval * 2,
            untrustedCertificateHandler: untrustedCertificateHandler
        )
    }

    // MARK: - Profile S (Device & Media)

    public func getDeviceInformation() async throws -> ONVIFDeviceInformation {
        let body = "<tds:GetDeviceInformation xmlns:tds=\"http://www.onvif.org/ver10/device/wsdl\"/>"
        let responseData = try await sendSOAP(
            to: deviceServiceURL,
            action: "http://www.onvif.org/ver10/device/wsdl/GetDeviceInformation",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseDeviceInformation(responseData)
    }

    public func getCapabilities(forceRefresh: Bool = false) async throws -> ONVIFCapabilities {
        if !forceRefresh, let cachedCapabilities {
            return cachedCapabilities
        }
        let body = """
        <tds:GetCapabilities xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
          <tds:Category>All</tds:Category>
        </tds:GetCapabilities>
        """
        let responseData = try await sendSOAP(
            to: deviceServiceURL,
            action: "http://www.onvif.org/ver10/device/wsdl/GetCapabilities",
            bodyXML: body
        )
        let capabilities = try ONVIFXMLParser.parseCapabilities(responseData)
        cachedCapabilities = capabilities
        return capabilities
    }

    public func getProfiles() async throws -> [ONVIFProfile] {
        let mediaURL = try await resolveServiceURL(\.mediaXAddr, serviceName: "Media")
        let body = "<trt:GetProfiles xmlns:trt=\"http://www.onvif.org/ver10/media/wsdl\"/>"
        let responseData = try await sendSOAP(
            to: mediaURL,
            action: "http://www.onvif.org/ver10/media/wsdl/GetProfiles",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseProfiles(responseData)
    }

    public func getStreamUri(
        profileToken: String,
        transport: ONVIFStreamTransport = .rtspOverTCP
    ) async throws -> ONVIFMediaURI {
        let mediaURL = try await resolveServiceURL(\.mediaXAddr, serviceName: "Media")
        let escapedToken = Self.escapeXML(profileToken)
        let body = """
        <trt:GetStreamUri xmlns:trt="http://www.onvif.org/ver10/media/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
          <trt:StreamSetup>
            <tt:Stream>RTP-Unicast</tt:Stream>
            <tt:Transport>
              <tt:Protocol>\(transport.soapTransportProtocol)</tt:Protocol>
            </tt:Transport>
          </trt:StreamSetup>
          <trt:ProfileToken>\(escapedToken)</trt:ProfileToken>
        </trt:GetStreamUri>
        """
        let responseData = try await sendSOAP(
            to: mediaURL,
            action: "http://www.onvif.org/ver10/media/wsdl/GetStreamUri",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseMediaURI(responseData)
    }

    public func getSnapshotUri(profileToken: String) async throws -> ONVIFMediaURI {
        let mediaURL = try await resolveServiceURL(\.mediaXAddr, serviceName: "Media")
        let escapedToken = Self.escapeXML(profileToken)
        let body = """
        <trt:GetSnapshotUri xmlns:trt="http://www.onvif.org/ver10/media/wsdl">
          <trt:ProfileToken>\(escapedToken)</trt:ProfileToken>
        </trt:GetSnapshotUri>
        """
        let responseData = try await sendSOAP(
            to: mediaURL,
            action: "http://www.onvif.org/ver10/media/wsdl/GetSnapshotUri",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseMediaURI(responseData)
    }

    // MARK: - PTZ Service

    public func continuousMove(
        profileToken: String,
        pan: Double,
        tilt: Double,
        zoom: Double,
        timeout: String? = nil
    ) async throws {
        let ptzURL = try await resolveServiceURL(\.ptzXAddr, serviceName: "PTZ")
        let timeoutElement = timeout.map { "<tptz:Timeout>\(Self.escapeXML($0))</tptz:Timeout>" } ?? ""
        let body = """
        <tptz:ContinuousMove xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
          <tptz:ProfileToken>\(Self.escapeXML(profileToken))</tptz:ProfileToken>
          <tptz:Velocity>
            <tt:PanTilt x="\(Self.formatDouble(pan))" y="\(Self.formatDouble(tilt))"/>
            <tt:Zoom x="\(Self.formatDouble(zoom))"/>
          </tptz:Velocity>
          \(timeoutElement)
        </tptz:ContinuousMove>
        """
        _ = try await sendSOAP(
            to: ptzURL,
            action: "http://www.onvif.org/ver20/ptz/wsdl/ContinuousMove",
            bodyXML: body
        )
    }

    public func relativeMove(
        profileToken: String,
        pan: Double,
        tilt: Double,
        zoom: Double
    ) async throws {
        let ptzURL = try await resolveServiceURL(\.ptzXAddr, serviceName: "PTZ")
        let body = """
        <tptz:RelativeMove xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
          <tptz:ProfileToken>\(Self.escapeXML(profileToken))</tptz:ProfileToken>
          <tptz:Translation>
            <tt:PanTilt x="\(Self.formatDouble(pan))" y="\(Self.formatDouble(tilt))"/>
            <tt:Zoom x="\(Self.formatDouble(zoom))"/>
          </tptz:Translation>
        </tptz:RelativeMove>
        """
        _ = try await sendSOAP(
            to: ptzURL,
            action: "http://www.onvif.org/ver20/ptz/wsdl/RelativeMove",
            bodyXML: body
        )
    }

    public func stop(profileToken: String, panTilt: Bool = true, zoom: Bool = true) async throws {
        let ptzURL = try await resolveServiceURL(\.ptzXAddr, serviceName: "PTZ")
        let body = """
        <tptz:Stop xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl">
          <tptz:ProfileToken>\(Self.escapeXML(profileToken))</tptz:ProfileToken>
          <tptz:PanTilt>\(panTilt ? "true" : "false")</tptz:PanTilt>
          <tptz:Zoom>\(zoom ? "true" : "false")</tptz:Zoom>
        </tptz:Stop>
        """
        _ = try await sendSOAP(
            to: ptzURL,
            action: "http://www.onvif.org/ver20/ptz/wsdl/Stop",
            bodyXML: body
        )
    }

    public func getPresets(profileToken: String) async throws -> [ONVIFPTZPreset] {
        let ptzURL = try await resolveServiceURL(\.ptzXAddr, serviceName: "PTZ")
        let body = """
        <tptz:GetPresets xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl">
          <tptz:ProfileToken>\(Self.escapeXML(profileToken))</tptz:ProfileToken>
        </tptz:GetPresets>
        """
        let responseData = try await sendSOAP(
            to: ptzURL,
            action: "http://www.onvif.org/ver20/ptz/wsdl/GetPresets",
            bodyXML: body
        )
        return try ONVIFXMLParser.parsePresets(responseData)
    }

    public func gotoPreset(
        profileToken: String,
        presetToken: String,
        speedPan: Double? = nil,
        speedTilt: Double? = nil,
        speedZoom: Double? = nil
    ) async throws {
        let ptzURL = try await resolveServiceURL(\.ptzXAddr, serviceName: "PTZ")
        var speedXML = ""
        if speedPan != nil || speedTilt != nil || speedZoom != nil {
            let panTilt = (speedPan != nil || speedTilt != nil)
                ? "<tt:PanTilt x=\"\(Self.formatDouble(speedPan ?? 1.0))\" y=\"\(Self.formatDouble(speedTilt ?? 1.0))\"/>"
                : ""
            let zoom = speedZoom.map { "<tt:Zoom x=\"\(Self.formatDouble($0))\"/>" } ?? ""
            speedXML = "<tptz:Speed>\(panTilt)\(zoom)</tptz:Speed>"
        }

        let body = """
        <tptz:GotoPreset xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
          <tptz:ProfileToken>\(Self.escapeXML(profileToken))</tptz:ProfileToken>
          <tptz:PresetToken>\(Self.escapeXML(presetToken))</tptz:PresetToken>
          \(speedXML)
        </tptz:GotoPreset>
        """
        _ = try await sendSOAP(
            to: ptzURL,
            action: "http://www.onvif.org/ver20/ptz/wsdl/GotoPreset",
            bodyXML: body
        )
    }

    @discardableResult
    public func setPreset(
        profileToken: String,
        presetName: String?,
        presetToken: String? = nil
    ) async throws -> String {
        let ptzURL = try await resolveServiceURL(\.ptzXAddr, serviceName: "PTZ")
        let nameXML = presetName.map { "<tptz:PresetName>\(Self.escapeXML($0))</tptz:PresetName>" } ?? ""
        let tokenXML = presetToken.map { "<tptz:PresetToken>\(Self.escapeXML($0))</tptz:PresetToken>" } ?? ""
        let body = """
        <tptz:SetPreset xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl">
          <tptz:ProfileToken>\(Self.escapeXML(profileToken))</tptz:ProfileToken>
          \(nameXML)
          \(tokenXML)
        </tptz:SetPreset>
        """
        let responseData = try await sendSOAP(
            to: ptzURL,
            action: "http://www.onvif.org/ver20/ptz/wsdl/SetPreset",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseSetPresetResponse(responseData)
    }

    public func gotoHomePosition(profileToken: String) async throws {
        let ptzURL = try await resolveServiceURL(\.ptzXAddr, serviceName: "PTZ")
        let body = """
        <tptz:GotoHomePosition xmlns:tptz="http://www.onvif.org/ver20/ptz/wsdl">
          <tptz:ProfileToken>\(Self.escapeXML(profileToken))</tptz:ProfileToken>
        </tptz:GotoHomePosition>
        """
        _ = try await sendSOAP(
            to: ptzURL,
            action: "http://www.onvif.org/ver20/ptz/wsdl/GotoHomePosition",
            bodyXML: body
        )
    }

    // MARK: - Imaging & Device Control

    public func setImagingSettings(
        videoSourceToken: String,
        settings: ONVIFImagingSettings,
        forcePersistence: Bool = true
    ) async throws {
        let imagingURL = try await resolveServiceURL(\.imagingXAddr, serviceName: "Imaging")
        var fields = ""
        if let brightness = settings.brightness {
            fields += "<tt:Brightness>\(Self.formatDouble(brightness))</tt:Brightness>"
        }
        if let contrast = settings.contrast {
            fields += "<tt:Contrast>\(Self.formatDouble(contrast))</tt:Contrast>"
        }
        if let saturation = settings.colorSaturation {
            fields += "<tt:ColorSaturation>\(Self.formatDouble(saturation))</tt:ColorSaturation>"
        }
        if let sharpness = settings.sharpness {
            fields += "<tt:Sharpness>\(Self.formatDouble(sharpness))</tt:Sharpness>"
        }
        if let irCut = settings.irCutFilter {
            fields += "<tt:IrCutFilter>\(Self.escapeXML(irCut))</tt:IrCutFilter>"
        }

        let body = """
        <timg:SetImagingSettings xmlns:timg="http://www.onvif.org/ver20/imaging/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
          <timg:VideoSourceToken>\(Self.escapeXML(videoSourceToken))</timg:VideoSourceToken>
          <timg:ImagingSettings>
            \(fields)
          </timg:ImagingSettings>
          <timg:ForcePersistence>\(forcePersistence ? "true" : "false")</timg:ForcePersistence>
        </timg:SetImagingSettings>
        """
        _ = try await sendSOAP(
            to: imagingURL,
            action: "http://www.onvif.org/ver20/imaging/wsdl/SetImagingSettings",
            bodyXML: body
        )
    }

    @discardableResult
    public func systemReboot() async throws -> String {
        let body = "<tds:SystemReboot xmlns:tds=\"http://www.onvif.org/ver10/device/wsdl\"/>"
        let responseData = try await sendSOAP(
            to: deviceServiceURL,
            action: "http://www.onvif.org/ver10/device/wsdl/SystemReboot",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseSystemRebootResponse(responseData)
    }

    // MARK: - Profile G (Search & Replay)

    public func findRecordings(
        maxMatches: Int = 50,
        keepAliveTime: String = "PT30S",
        startPoint: Date? = nil,
        endPoint: Date? = nil
    ) async throws -> String {
        let searchURL = try await resolveServiceURL(\.searchXAddr, fallback: \.recordingXAddr, serviceName: "Search")
        let scopeXML = """
        <tse:Scope>
          <tt:IncludedSources/>
        </tse:Scope>
        """
        let _ = (startPoint, endPoint) // Kept in signature for forward SearchFilter extension
        let body = """
        <tse:FindRecordings xmlns:tse="http://www.onvif.org/ver10/search/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
          \(scopeXML)
          <tse:MaxMatches>\(max(1, maxMatches))</tse:MaxMatches>
          <tse:KeepAliveTime>\(Self.escapeXML(keepAliveTime))</tse:KeepAliveTime>
        </tse:FindRecordings>
        """
        let responseData = try await sendSOAP(
            to: searchURL,
            action: "http://www.onvif.org/ver10/search/wsdl/FindRecordings",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseFindRecordingsResponse(responseData)
    }

    public func getRecordingSearchResults(
        searchToken: String,
        minResults: Int = 1,
        maxResults: Int = 50,
        waitTime: String = "PT5S"
    ) async throws -> [ONVIFRecordingSummary] {
        let searchURL = try await resolveServiceURL(\.searchXAddr, fallback: \.recordingXAddr, serviceName: "Search")
        let body = """
        <tse:GetRecordingSearchResults xmlns:tse="http://www.onvif.org/ver10/search/wsdl">
          <tse:SearchToken>\(Self.escapeXML(searchToken))</tse:SearchToken>
          <tse:MinResults>\(max(0, minResults))</tse:MinResults>
          <tse:MaxResults>\(max(1, maxResults))</tse:MaxResults>
          <tse:WaitTime>\(Self.escapeXML(waitTime))</tse:WaitTime>
        </tse:GetRecordingSearchResults>
        """
        let responseData = try await sendSOAP(
            to: searchURL,
            action: "http://www.onvif.org/ver10/search/wsdl/GetRecordingSearchResults",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseRecordingSearchResults(responseData)
    }

    public func getReplayUri(
        recordingToken: String,
        transport: ONVIFStreamTransport = .rtspOverTCP
    ) async throws -> ONVIFMediaURI {
        let replayURL = try await resolveServiceURL(\.replayXAddr, serviceName: "Replay")
        let body = """
        <trp:GetReplayUri xmlns:trp="http://www.onvif.org/ver10/replay/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
          <trp:StreamSetup>
            <tt:Stream>RTP-Unicast</tt:Stream>
            <tt:Transport>
              <tt:Protocol>\(transport.soapTransportProtocol)</tt:Protocol>
            </tt:Transport>
          </trp:StreamSetup>
          <trp:RecordingToken>\(Self.escapeXML(recordingToken))</trp:RecordingToken>
        </trp:GetReplayUri>
        """
        let responseData = try await sendSOAP(
            to: replayURL,
            action: "http://www.onvif.org/ver10/replay/wsdl/GetReplayUri",
            bodyXML: body
        )
        return try ONVIFXMLParser.parseMediaURI(responseData)
    }

    // MARK: - WS-Security & SOAP Transport

    /// Generates an OASIS WS-Security `UsernameToken` `PasswordDigest` SOAP header block.
    ///
    /// `PasswordDigest = Base64(SHA1(nonce + created + password))`
    public static func makeUsernameTokenHeader(
        username: String,
        password: String,
        nonce: Data? = nil,
        created: String? = nil
    ) -> String {
        let nonceBytes = nonce ?? randomBytes(count: 16)
        let createdTimestamp = created ?? iso8601UTCString(from: Date())

        var digestInput = Data()
        digestInput.append(nonceBytes)
        digestInput.append(Data(createdTimestamp.utf8))
        digestInput.append(Data(password.utf8))

        let sha1Digest = Data(Insecure.SHA1.hash(data: digestInput))
        let passwordDigest = sha1Digest.base64EncodedString()
        let nonceBase64 = nonceBytes.base64EncodedString()

        return """
        <wsse:Security s:mustUnderstand="1" xmlns:wsse="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd" xmlns:wsu="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">
          <wsse:UsernameToken>
            <wsse:Username>\(escapeXML(username))</wsse:Username>
            <wsse:Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">\(passwordDigest)</wsse:Password>
            <wsse:Nonce EncodingType="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary">\(nonceBase64)</wsse:Nonce>
            <wsu:Created>\(escapeXML(createdTimestamp))</wsu:Created>
          </wsse:UsernameToken>
        </wsse:Security>
        """
    }

    /// Wraps a SOAP body inside a SOAP 1.2 envelope with optional WS-Security header.
    public static func buildSOAPEnvelope(
        bodyXML: String,
        username: String?,
        password: String?,
        nonce: Data? = nil,
        created: String? = nil
    ) -> Data {
        let headerXML: String
        if let username, !username.isEmpty {
            let securityBlock = makeUsernameTokenHeader(
                username: username,
                password: password ?? "",
                nonce: nonce,
                created: created
            )
            headerXML = "<s:Header>\(securityBlock)</s:Header>"
        } else {
            headerXML = ""
        }

        let envelope = """
        <?xml version="1.0" encoding="UTF-8"?>
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
          \(headerXML)
          <s:Body>
            \(bodyXML)
          </s:Body>
        </s:Envelope>
        """
        return Data(envelope.utf8)
    }

    // MARK: - Private Request Helpers

    private func resolveServiceURL(
        _ keyPath: KeyPath<ONVIFCapabilities, URL?>,
        fallback: KeyPath<ONVIFCapabilities, URL?>? = nil,
        serviceName: String
    ) async throws -> URL {
        let caps = try await getCapabilities()
        if let url = caps[keyPath: keyPath] {
            return url
        }
        if let fallback, let fallbackURL = caps[keyPath: fallback] {
            return fallbackURL
        }
        throw ONVIFError.missingServiceEndpoint(serviceName)
    }

    private func sendSOAP(to url: URL, action: String, bodyXML: String) async throws -> Data {
        let payload = Self.buildSOAPEnvelope(
            bodyXML: bodyXML,
            username: username,
            password: password
        )

        var request = makeSOAPRequest(url: url, action: action, payload: payload)
        if let username, !username.isEmpty {
            let uri = HTTPDigestAuth.requestURIPathAndQuery(for: url)
            if authMethod == .basic {
                request.setValue(
                    HTTPBasicAuth.authorizationHeader(username: username, password: password ?? ""),
                    forHTTPHeaderField: "Authorization"
                )
            } else if let existingDigest = await digestSession.nextAuthorizationHeader(
                username: username,
                password: password ?? "",
                method: "POST",
                uri: uri,
                entityBody: payload
            ) {
                request.setValue(existingDigest, forHTTPHeaderField: "Authorization")
            }
        }

        let (data, httpResponse) = try await performDataTask(request)

        if httpResponse.statusCode == 401,
           let username, !username.isEmpty,
           authMethod != .none {
            let authHeaders = Self.extractWWWAuthenticateHeaders(from: httpResponse)
            let challenges = HTTPDigestAuth.parseChallenges(from: authHeaders)
            if let digestChallenge = challenges.compactMap({ item -> DigestChallenge? in
                if case let .digest(challenge) = item { return challenge }
                return nil
            }).first, authMethod == .auto || authMethod == .digest {
                await digestSession.updateChallenge(digestChallenge)
                let uri = HTTPDigestAuth.requestURIPathAndQuery(for: url)
                if let authValue = await digestSession.nextAuthorizationHeader(
                    username: username,
                    password: password ?? "",
                    method: "POST",
                    uri: uri,
                    entityBody: payload
                ) {
                    var retryRequest = makeSOAPRequest(url: url, action: action, payload: payload)
                    retryRequest.setValue(authValue, forHTTPHeaderField: "Authorization")
                    let (retryData, retryResponse) = try await performDataTask(retryRequest)
                    return try validateSOAPResponse(data: retryData, response: retryResponse)
                }
            } else if let authValue = HTTPDigestAuth.authorizationHeader(
                for: authMethod,
                wwwAuthenticateHeaders: authHeaders,
                username: username,
                password: password ?? "",
                method: "POST",
                uri: HTTPDigestAuth.requestURIPathAndQuery(for: url),
                entityBody: payload
            ) {
                var retryRequest = makeSOAPRequest(url: url, action: action, payload: payload)
                retryRequest.setValue(authValue, forHTTPHeaderField: "Authorization")
                let (retryData, retryResponse) = try await performDataTask(retryRequest)
                return try validateSOAPResponse(data: retryData, response: retryResponse)
            }
            throw ONVIFError.unauthorized
        }

        return try validateSOAPResponse(data: data, response: httpResponse)
    }

    private func makeSOAPRequest(url: URL, action: String, payload: Data) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue(
            "application/soap+xml; charset=utf-8; action=\"\(action)\"",
            forHTTPHeaderField: "Content-Type"
        )
        return request
    }

    private func performDataTask(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ONVIFError.networkError(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ONVIFError.networkError("Non-HTTP response received")
        }
        return (data, httpResponse)
    }

    private func validateSOAPResponse(data: Data, response: HTTPURLResponse) throws -> Data {
        if let fault = ONVIFXMLParser.parseSOAPFaultIfPresent(data) {
            throw fault
        }
        if response.statusCode == 401 {
            throw ONVIFError.unauthorized
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            let bodyString = String(data: data, encoding: .utf8)
            throw ONVIFError.httpError(statusCode: response.statusCode, body: bodyString)
        }
        return data
    }

    private static func extractWWWAuthenticateHeaders(from response: HTTPURLResponse) -> [String] {
        var headers: [String] = []
        for (key, value) in response.allHeaderFields {
            if let keyStr = key as? String,
               keyStr.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame,
               let valStr = value as? String {
                headers.append(valStr)
            }
        }
        return headers
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0 ... 255)
            }
        }
        return Data(bytes)
    }

    private static func iso8601UTCString(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func formatDouble(_ value: Double) -> String {
        String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    static func escapeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - Pure-Swift XMLParser Response Extractors

/// Lightweight `XMLParser`-based ONVIF SOAP response parsers (namespace-prefix agnostic).
public enum ONVIFXMLParser: Sendable {
    public static func parseSOAPFaultIfPresent(_ data: Data) -> ONVIFError? {
        guard !data.isEmpty else { return nil }
        let tree = try? XMLNodeParser.parse(data: data)
        guard let faultNode = tree?.firstDescendant(localName: "Fault") else {
            return nil
        }

        // SOAP 1.2: Code/Value, Code/Subcode/Value, Reason/Text
        // SOAP 1.1: faultcode, faultstring
        let code = faultNode.firstDescendant(localName: "Code")?
            .firstChild(localName: "Value")?.trimmedText
            ?? faultNode.firstChild(localName: "faultcode")?.trimmedText
        let subcode = faultNode.firstDescendant(localName: "Subcode")?
            .firstChild(localName: "Value")?.trimmedText
        let reason = faultNode.firstDescendant(localName: "Reason")?
            .firstDescendant(localName: "Text")?.trimmedText
            ?? faultNode.firstChild(localName: "faultstring")?.trimmedText

        return .soapFault(code: code, subcode: subcode, reason: reason)
    }

    public static func parseDeviceInformation(_ data: Data) throws -> ONVIFDeviceInformation {
        let root = try XMLNodeParser.parse(data: data)
        let scope = root.firstDescendant(localName: "GetDeviceInformationResponse") ?? root
        return ONVIFDeviceInformation(
            manufacturer: scope.firstDescendant(localName: "Manufacturer")?.trimmedText ?? "",
            model: scope.firstDescendant(localName: "Model")?.trimmedText ?? "",
            firmwareVersion: scope.firstDescendant(localName: "FirmwareVersion")?.trimmedText ?? "",
            serialNumber: scope.firstDescendant(localName: "SerialNumber")?.trimmedText ?? "",
            hardwareId: scope.firstDescendant(localName: "HardwareId")?.trimmedText ?? ""
        )
    }

    public static func parseCapabilities(_ data: Data) throws -> ONVIFCapabilities {
        let root = try XMLNodeParser.parse(data: data)
        let capsNode = root.firstDescendant(localName: "Capabilities") ?? root

        func xAddr(in sectionName: String) -> URL? {
            guard let section = capsNode.firstDescendant(localName: sectionName),
                  let raw = section.firstChild(localName: "XAddr")?.trimmedText else {
                return nil
            }
            return URL(string: raw)
        }

        let ext = capsNode.firstDescendant(localName: "Extension")
        func extXAddr(_ sectionName: String) -> URL? {
            guard let section = ext?.firstDescendant(localName: sectionName),
                  let raw = section.firstChild(localName: "XAddr")?.trimmedText else {
                return nil
            }
            return URL(string: raw)
        }

        return ONVIFCapabilities(
            deviceXAddr: xAddr(in: "Device"),
            mediaXAddr: xAddr(in: "Media"),
            media2XAddr: extXAddr("Media2"),
            ptzXAddr: xAddr(in: "PTZ"),
            imagingXAddr: xAddr(in: "Imaging"),
            eventsXAddr: xAddr(in: "Events"),
            recordingXAddr: extXAddr("Recording") ?? xAddr(in: "Recording"),
            replayXAddr: extXAddr("Replay") ?? xAddr(in: "Replay"),
            searchXAddr: extXAddr("Search") ?? xAddr(in: "Search")
        )
    }

    public static func parseProfiles(_ data: Data) throws -> [ONVIFProfile] {
        let root = try XMLNodeParser.parse(data: data)
        let profileNodes = root.descendants(localName: "Profiles")

        return profileNodes.compactMap { node in
            guard let token = node.attributes["token"] else { return nil }
            let name = node.firstChild(localName: "Name")?.trimmedText ?? token

            let videoSource = node.firstChild(localName: "VideoSourceConfiguration")
            let videoSourceToken = videoSource?.firstChild(localName: "SourceToken")?.trimmedText

            let videoEncoder = node.firstChild(localName: "VideoEncoderConfiguration")
            let encodingStr = videoEncoder?.firstChild(localName: "Encoding")?.trimmedText
            let resolution = videoEncoder?.firstChild(localName: "Resolution")
            let width = resolution?.firstChild(localName: "Width").flatMap { Int($0.trimmedText) }
            let height = resolution?.firstChild(localName: "Height").flatMap { Int($0.trimmedText) }
            let rateControl = videoEncoder?.firstChild(localName: "RateControl")
            let fps = rateControl?.firstChild(localName: "FrameRateLimit").flatMap { Int($0.trimmedText) }
            let bitrate = rateControl?.firstChild(localName: "BitrateLimit").flatMap { Int($0.trimmedText) }

            let ptzConfig = node.firstChild(localName: "PTZConfiguration")
            let ptzNodeToken = ptzConfig?.firstChild(localName: "NodeToken")?.trimmedText

            let hasAudio = node.firstChild(localName: "AudioEncoderConfiguration") != nil ||
                node.firstChild(localName: "AudioSourceConfiguration") != nil

            return ONVIFProfile(
                token: token,
                name: name,
                videoEncoding: encodingStr.map { ONVIFVideoEncoding(rawString: $0) },
                width: width,
                height: height,
                frameRateLimit: fps,
                bitrateLimit: bitrate,
                ptzNodeToken: ptzNodeToken,
                videoSourceToken: videoSourceToken,
                hasAudio: hasAudio
            )
        }
    }

    public static func parseMediaURI(_ data: Data) throws -> ONVIFMediaURI {
        let root = try XMLNodeParser.parse(data: data)
        let container = root.firstDescendant(localName: "MediaUri") ?? root
        guard let uriText = container.firstDescendant(localName: "Uri")?.trimmedText,
              let url = URL(string: uriText) else {
            throw ONVIFError.xmlParseError("Missing or invalid <Uri> element in ONVIF response")
        }

        let invalidAfterConnect = container.firstDescendant(localName: "InvalidAfterConnect")?.trimmedText.lowercased() == "true"
        let invalidAfterReboot = container.firstDescendant(localName: "InvalidAfterReboot")?.trimmedText.lowercased() == "true"
        let timeout = container.firstDescendant(localName: "Timeout")?.trimmedText

        return ONVIFMediaURI(
            uri: url,
            invalidAfterConnect: invalidAfterConnect,
            invalidAfterReboot: invalidAfterReboot,
            timeout: timeout
        )
    }

    public static func parsePresets(_ data: Data) throws -> [ONVIFPTZPreset] {
        let root = try XMLNodeParser.parse(data: data)
        let presetNodes = root.descendants(localName: "Preset")
        return presetNodes.compactMap { node in
            guard let token = node.attributes["token"] else { return nil }
            let name = node.firstChild(localName: "Name")?.trimmedText
            return ONVIFPTZPreset(token: token, name: name)
        }
    }

    public static func parseSetPresetResponse(_ data: Data) throws -> String {
        let root = try XMLNodeParser.parse(data: data)
        guard let token = root.firstDescendant(localName: "PresetToken")?.trimmedText,
              !token.isEmpty else {
            throw ONVIFError.xmlParseError("Missing <PresetToken> in SetPresetResponse")
        }
        return token
    }

    public static func parseSystemRebootResponse(_ data: Data) throws -> String {
        let root = try XMLNodeParser.parse(data: data)
        return root.firstDescendant(localName: "Message")?.trimmedText ?? "Rebooting"
    }

    public static func parseFindRecordingsResponse(_ data: Data) throws -> String {
        let root = try XMLNodeParser.parse(data: data)
        guard let token = root.firstDescendant(localName: "SearchToken")?.trimmedText,
              !token.isEmpty else {
            throw ONVIFError.xmlParseError("Missing <SearchToken> in FindRecordingsResponse")
        }
        return token
    }

    public static func parseRecordingSearchResults(_ data: Data) throws -> [ONVIFRecordingSummary] {
        let root = try XMLNodeParser.parse(data: data)
        let infoNodes = root.descendants(localName: "RecordingInformation")

        return infoNodes.compactMap { node -> ONVIFRecordingSummary? in
            guard let recordingToken = node.firstChild(localName: "RecordingToken")?.trimmedText,
                  !recordingToken.isEmpty else {
                return nil
            }
            let sourceId = node.firstChild(localName: "Source")?.firstChild(localName: "SourceId")?.trimmedText
            let earliest = node.firstChild(localName: "EarliestRecording").flatMap { parseISO8601($0.trimmedText) }
            let latest = node.firstChild(localName: "LatestRecording").flatMap { parseISO8601($0.trimmedText) }
            let content = node.firstChild(localName: "Content")?.trimmedText

            let tracks = node.children(localName: "Track").compactMap { trackNode -> ONVIFRecordingTrack? in
                guard let trackToken = trackNode.firstChild(localName: "TrackToken")?.trimmedText else {
                    return nil
                }
                let trackType = trackNode.firstChild(localName: "TrackType")?.trimmedText
                let description = trackNode.firstChild(localName: "Description")?.trimmedText
                return ONVIFRecordingTrack(
                    trackToken: trackToken,
                    trackType: trackType,
                    description: description
                )
            }

            return ONVIFRecordingSummary(
                recordingToken: recordingToken,
                sourceId: sourceId,
                earliestRecording: earliest,
                latestRecording: latest,
                content: content,
                tracks: tracks,
                eventSource: .onvifProfileG
            )
        }
    }

    private static func parseISO8601(_ value: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }
}

// MARK: - Minimal DOM Tree over XMLParser

private final class XMLNode {
    let localName: String
    let attributes: [String: String]
    var text = ""
    var children: [XMLNode] = []

    init(localName: String, attributes: [String: String]) {
        self.localName = localName
        self.attributes = attributes
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func firstChild(localName name: String) -> XMLNode? {
        children.first { $0.localName == name }
    }

    func children(localName name: String) -> [XMLNode] {
        children.filter { $0.localName == name }
    }

    func firstDescendant(localName name: String) -> XMLNode? {
        for child in children {
            if child.localName == name {
                return child
            }
            if let match = child.firstDescendant(localName: name) {
                return match
            }
        }
        return nil
    }

    func descendants(localName name: String) -> [XMLNode] {
        var result: [XMLNode] = []
        for child in children {
            if child.localName == name {
                result.append(child)
            }
            result.append(contentsOf: child.descendants(localName: name))
        }
        return result
    }
}

private final class XMLNodeParser: NSObject, XMLParserDelegate {
    private var stack: [XMLNode] = []
    private var root: XMLNode?

    static func parse(data: Data) throws -> XMLNode {
        let delegate = XMLNodeParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse(), let root = delegate.root else {
            let reason = parser.parserError?.localizedDescription ?? "Malformed XML payload"
            throw ONVIFError.xmlParseError(reason)
        }
        return root
    }

    private static func stripPrefix(_ name: String) -> String {
        if let idx = name.lastIndex(of: ":") {
            return String(name[name.index(after: idx)...])
        }
        return name
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let node = XMLNode(localName: Self.stripPrefix(elementName), attributes: attributeDict)
        if let parent = stack.last {
            parent.children.append(node)
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if !stack.isEmpty {
            stack.removeLast()
        }
    }
}
