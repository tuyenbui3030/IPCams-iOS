import Foundation
import IPCamsCore
import IPCamsNetwork
import Network
import os

/// RTSP media transport framing mode.
public enum RTSPTransportMode: String, Codable, Sendable, CaseIterable, Hashable {
    case tcpInterleaved
    case udp
    case udpMulticast
}

/// Errors thrown by `RTSPClient`.
public enum RTSPClientError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case connectionFailed(String)
    case timeout(String)
    case protocolError(String)
    case unauthorized
    case httpStatusError(statusCode: Int, reason: String)
    case unsupportedTransport(String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let detail):
            return "Invalid stream URL: \(detail)"
        case .connectionFailed(let detail):
            return "Connection failed: \(detail)"
        case .timeout(let detail):
            return "Connection timed out: \(detail)"
        case .protocolError(let detail):
            return "RTSP protocol error: \(detail)"
        case .unauthorized:
            return "Authentication failed (401 Unauthorized). Check username and password."
        case .httpStatusError(let statusCode, let reason):
            let suffix = reason.isEmpty ? "" : " (\(reason))"
            return "Server returned status \(statusCode)\(suffix)"
        case .unsupportedTransport(let detail):
            return "Unsupported transport: \(detail)"
        case .disconnected:
            return "Stream disconnected."
        }
    }
}

/// Parsed RTSP response message (RFC 2326 / RFC 7826).
public struct RTSPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let headers: [String: String]
    public let wwwAuthenticateHeaders: [String]
    public let body: Data

    public init(
        statusCode: Int,
        reasonPhrase: String,
        headers: [String: String] = [:],
        wwwAuthenticateHeaders: [String] = [],
        body: Data = Data()
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.headers = headers
        self.wwwAuthenticateHeaders = wwwAuthenticateHeaders
        self.body = body
    }

    public func headerValue(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    /// Parses `Session: <id>;timeout=<seconds>` into `(sessionID, timeoutSeconds)`.
    public var parsedSessionHeader: (sessionID: String, timeoutSeconds: TimeInterval?)? {
        guard let raw = headerValue("session") else { return nil }
        let parts = raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let sessionID = parts.first, !sessionID.isEmpty else { return nil }
        var timeout: TimeInterval?
        for part in parts.dropFirst() {
            let lower = part.lowercased()
            if lower.hasPrefix("timeout="), let val = TimeInterval(lower.dropFirst(8)) {
                timeout = val
            }
        }
        return (sessionID, timeout)
    }

    public var contentBaseURL: URL? {
        if let base = headerValue("content-base") ?? headerValue("content-location") {
            return URL(string: base)
        }
        return nil
    }
}

/// Demultiplexed frame emitted from an RTSP TCP stream (either an RTSP response or `$` interleaved RTP/RTCP).
public enum RTSPTCPFrame: Sendable, Equatable {
    case response(RTSPResponse)
    case interleaved(channel: UInt8, payload: Data)
}

/// Stateful framer that splits a raw RTSP-over-TCP byte stream into RTSP text responses and `$` interleaved binary frames.
public struct RTSPTCPStreamFramer: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    public mutating func nextFrame() throws -> RTSPTCPFrame? {
        while !buffer.isEmpty {
            let first = buffer[buffer.startIndex]

            // Skip stray CRLF keepalive whitespace outside frames
            if first == 0x0D || first == 0x0A {
                buffer.removeFirst()
                continue
            }

            // RFC 2326 Section 10.12: '$' (0x24) + 1-byte channel + 2-byte big-endian length
            if first == 0x24 {
                guard buffer.count >= 4 else { return nil }
                let b1 = buffer[buffer.startIndex + 1]
                let b2 = buffer[buffer.startIndex + 2]
                let b3 = buffer[buffer.startIndex + 3]
                let length = (Int(b2) << 8) | Int(b3)
                guard buffer.count >= 4 + length else { return nil }
                let payloadStart = buffer.startIndex + 4
                let payload = buffer.subdata(in: payloadStart..<(payloadStart + length))
                buffer.removeFirst(4 + length)
                return .interleaved(channel: b1, payload: payload)
            }

            // RTSP text response terminated by \r\n\r\n (or \n\n)
            let crlfSep = Data([0x0D, 0x0A, 0x0D, 0x0A])
            let lfSep = Data([0x0A, 0x0A])

            let headerEndRange: Range<Data.Index>
            let sepLength: Int
            if let r = buffer.range(of: crlfSep) {
                headerEndRange = r
                sepLength = 4
            } else if let r = buffer.range(of: lfSep) {
                headerEndRange = r
                sepLength = 2
            } else {
                return nil
            }

            let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
            guard let headerString = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .isoLatin1) else {
                throw RTSPClientError.protocolError("Non-decodable RTSP header")
            }

            let parsedHeader = try Self.parseHeaderBlock(headerString)
            let contentLength = Int(parsedHeader.headers["content-length"] ?? "0") ?? 0
            let headerByteCount = buffer.distance(from: buffer.startIndex, to: headerEndRange.lowerBound) + sepLength
            guard buffer.count >= headerByteCount + contentLength else {
                return nil
            }

            let bodyStart = buffer.startIndex + headerByteCount
            let body = contentLength > 0
                ? buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
                : Data()
            buffer.removeFirst(headerByteCount + contentLength)

            return .response(
                RTSPResponse(
                    statusCode: parsedHeader.statusCode,
                    reasonPhrase: parsedHeader.reasonPhrase,
                    headers: parsedHeader.headers,
                    wwwAuthenticateHeaders: parsedHeader.wwwAuth,
                    body: body
                )
            )
        }
        return nil
    }

    private static func parseHeaderBlock(_ text: String) throws -> (
        statusCode: Int,
        reasonPhrase: String,
        headers: [String: String],
        wwwAuth: [String]
    ) {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        guard let statusLine = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            throw RTSPClientError.protocolError("Empty RTSP status line")
        }

        // RTSP/1.0 200 OK
        let statusParts = statusLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard statusParts.count >= 2,
              statusParts[0].uppercased().hasPrefix("RTSP/"),
              let code = Int(statusParts[1]) else {
            throw RTSPClientError.protocolError("Invalid RTSP status line: \(statusLine)")
        }
        let reason = statusParts.count >= 3 ? statusParts[2] : ""

        var headers: [String: String] = [:]
        var wwwAuth: [String] = []

        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "www-authenticate" {
                wwwAuth.append(val)
            }
            if let existing = headers[key] {
                headers[key] = "\(existing), \(val)"
            } else {
                headers[key] = val
            }
        }

        return (code, reason, headers, wwwAuth)
    }
}

private final class RTSPContinuationGate<T: Sendable>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var completed = false
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        let shouldResume = !completed
        completed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(with: result)
        }
    }
}

/// Pure-Swift RTSP 1.0 client built on `Network.framework` (`NWConnection`) supporting
/// TCP Interleaved (`$`), UDP unicast, UDP multicast, Digest/Basic auth (`HTTPDigestAuth`),
/// `GET_PARAMETER` keepalive, and ONVIF RTP metadata tracks.
public actor RTSPClient {
    public let url: URL
    public let username: String?
    public let password: String?
    public let authMethod: AuthMethod
    public let transportMode: RTSPTransportMode
    public let tlsPolicy: TLSPolicy
    public let requestTimeout: TimeInterval

    private let networkQueue = DispatchQueue(label: "com.ipcams.media.rtsp", qos: .userInitiated)
    private let digestSession = DigestAuthSession()
    private let depacketizer = RTPDepacketizer()

    private var connection: NWConnection?
    private var framer = RTSPTCPStreamFramer()
    private var cseq: Int = 0
    private var sessionID: String?
    private var sessionTimeout: TimeInterval = 45
    private var currentEpoch: UInt64 = 0
    private var isConnected = false
    private var isTearingDown = false

    // Pending RTSP response waiting on TCP receive loop
    private var pendingResponseWaiter: CheckedContinuation<RTSPResponse, Error>?
    private var queuedResponses: [RTSPResponse] = []

    // Interleaved channel -> media kind mapping
    private var channelKinds: [UInt8: SDPMediaKind] = [:]

    // UDP / Multicast receivers
    private var udpListeners: [NWListener] = []
    private var multicastGroups: [NWConnectionGroup] = []
    private var receiveTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?

    // Callbacks
    private var videoHandler: (@Sendable (EncodedMediaPacket) -> Void)?
    private var audioHandler: (@Sendable (EncodedAudioPacket) -> Void)?
    private var metadataHandler: (@Sendable (Data, TimeInterval) -> Void)?
    private var disconnectHandler: (@Sendable (Error?) -> Void)?

    public private(set) var parsedSDP: SDPSessionDescription?

    public init(
        url: URL,
        username: String? = nil,
        password: String? = nil,
        authMethod: AuthMethod = .auto,
        transportMode: RTSPTransportMode = .tcpInterleaved,
        tlsPolicy: TLSPolicy = .allowSelfSigned,
        requestTimeout: TimeInterval = 10
    ) {
        self.url = url
        self.username = username
        self.password = password
        self.authMethod = authMethod
        self.transportMode = transportMode
        self.tlsPolicy = tlsPolicy
        self.requestTimeout = max(2.0, requestTimeout)
    }

    public func setCallbacks(
        onVideoPacket: (@Sendable (EncodedMediaPacket) -> Void)?,
        onAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)? = nil,
        onONVIFMetadata: (@Sendable (Data, TimeInterval) -> Void)? = nil,
        onDisconnect: (@Sendable (Error?) -> Void)? = nil
    ) {
        self.videoHandler = onVideoPacket
        self.audioHandler = onAudioPacket
        self.metadataHandler = onONVIFMetadata
        self.disconnectHandler = onDisconnect
        depacketizer.onVideoPacket = onVideoPacket
        depacketizer.onAudioPacket = onAudioPacket
        depacketizer.onONVIFMetadata = onONVIFMetadata
    }

    /// Connects to the RTSP server, performs OPTIONS -> DESCRIBE -> SETUP -> PLAY,
    /// and begins streaming packets for the incremented `streamEpoch`.
    @discardableResult
    public func connect(streamEpoch: UInt64? = nil) async throws -> SDPSessionDescription {
        await disconnect(sendTeardown: false)

        guard let host = url.host, !host.isEmpty else {
            throw RTSPClientError.invalidURL(url.absoluteString)
        }
        let isTLS = url.scheme?.lowercased() == "rtsps"
        let portNumber = url.port ?? (isTLS ? 322 : 554)
        guard let portU16 = UInt16(exactly: portNumber),
              let nwPort = NWEndpoint.Port(rawValue: portU16) else {
            throw RTSPClientError.invalidURL("Invalid port \(portNumber)")
        }

        currentEpoch = streamEpoch ?? (currentEpoch &+ 1)
        isTearingDown = false
        cseq = 0
        sessionID = nil
        channelKinds.removeAll()
        framer.reset()
        queuedResponses.removeAll()

        let params = makeNWParameters(useTLS: isTLS)
        let nwConn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = nwConn

        try await openConnection(nwConn)
        isConnected = true
        startTCPReceiveLoop(nwConn)

        let sanitizedURI = sanitizedRTSPURI(from: url)

        // 1. OPTIONS
        _ = try? await sendAuthorizedRequest(method: "OPTIONS", uri: sanitizedURI)

        // 2. DESCRIBE
        let describeResp = try await sendAuthorizedRequest(
            method: "DESCRIBE",
            uri: sanitizedURI,
            extraHeaders: ["Accept": "application/sdp"]
        )
        guard (200..<300).contains(describeResp.statusCode) else {
            throw RTSPClientError.httpStatusError(statusCode: describeResp.statusCode, reason: describeResp.reasonPhrase)
        }
        guard let sdpString = String(data: describeResp.body, encoding: .utf8)
            ?? String(data: describeResp.body, encoding: .isoLatin1) else {
            throw RTSPClientError.protocolError("Empty or invalid SDP body")
        }

        let sdp = SDPParser.parse(sdpString)
        self.parsedSDP = sdp
        depacketizer.configure(streamEpoch: currentEpoch, session: sdp)

        let baseURL = describeResp.contentBaseURL ?? sanitizedURL(from: url)

        // 3. SETUP video, audio, and ONVIF metadata tracks
        var nextInterleavedChannel: UInt8 = 0
        let tracksToSetup: [SDPTrack] = [sdp.videoTrack, sdp.audioTrack, sdp.metadataTrack].compactMap { $0 }
        guard !tracksToSetup.isEmpty else {
            throw RTSPClientError.protocolError("No supported media tracks in SDP")
        }

        var setupSuccessCount = 0
        var videoTrackSucceeded = false

        for track in tracksToSetup {
            let isOptionalTrack = (track.kind != .video && sdp.videoTrack != nil)
            let trackURL = track.resolvedControlURL(baseURL: baseURL)
            var assignedRTPChannel: UInt8?

            do {
                let transportHeader: String

                switch transportMode {
                case .tcpInterleaved:
                    let rtpCh = nextInterleavedChannel
                    let rtcpCh = nextInterleavedChannel &+ 1
                    nextInterleavedChannel &+= 2
                    assignedRTPChannel = rtpCh
                    channelKinds[rtpCh] = track.kind
                    transportHeader = "RTP/AVP/TCP;unicast;interleaved=\(rtpCh)-\(rtcpCh)"

                case .udp:
                    let rtpPort = try await startUDPListener(trackKind: track.kind)
                    let rtcpPort = rtpPort &+ 1
                    transportHeader = "RTP/AVP;unicast;client_port=\(rtpPort)-\(rtcpPort)"

                case .udpMulticast:
                    let port = UInt16(clamping: track.port > 0 ? track.port : 5000)
                    if let multicastAddr = track.connectionAddress, !multicastAddr.isEmpty {
                        try await startMulticastGroup(address: multicastAddr, port: port, trackKind: track.kind)
                        transportHeader = "RTP/AVP;multicast;destination=\(multicastAddr);port=\(port)-\(port &+ 1)"
                    } else {
                        transportHeader = "RTP/AVP;multicast"
                    }
                }

                var setupHeaders = ["Transport": transportHeader]
                if let sid = sessionID {
                    setupHeaders["Session"] = sid
                }

                let setupResp = try await sendAuthorizedRequest(
                    method: "SETUP",
                    uri: trackURL.absoluteString,
                    extraHeaders: setupHeaders
                )
                guard (200..<300).contains(setupResp.statusCode) else {
                    throw RTSPClientError.httpStatusError(statusCode: setupResp.statusCode, reason: setupResp.reasonPhrase)
                }

                if let parsedSession = setupResp.parsedSessionHeader {
                    self.sessionID = parsedSession.sessionID
                    if let timeout = parsedSession.timeoutSeconds, timeout >= 5 {
                        self.sessionTimeout = timeout
                    }
                }

                // Rebind channel numbers if server overrode interleaved=X-Y in SETUP response
                if transportMode == .tcpInterleaved,
                   let serverTransport = setupResp.headerValue("transport"),
                   let negotiated = parseInterleavedChannels(from: serverTransport) {
                    if let assignedRTPChannel, assignedRTPChannel != negotiated.rtp {
                        channelKinds.removeValue(forKey: assignedRTPChannel)
                    }
                    channelKinds[negotiated.rtp] = track.kind
                }

                setupSuccessCount += 1
                if track.kind == .video {
                    videoTrackSucceeded = true
                }
            } catch {
                if let assignedRTPChannel {
                    channelKinds.removeValue(forKey: assignedRTPChannel)
                }
                if error is CancellationError || (error as? RTSPClientError) == .disconnected {
                    throw error
                }
                if !isOptionalTrack {
                    throw error
                }
                // Optional audio / ONVIF metadata SETUP rejected (e.g., Imou/Dahua); continue with remaining tracks.
            }
        }

        guard setupSuccessCount > 0, (sdp.videoTrack == nil || videoTrackSucceeded) else {
            throw RTSPClientError.protocolError("Failed to set up required media track")
        }

        // 4. PLAY
        var playHeaders = ["Range": "npt=0.000-"]
        if let sid = sessionID {
            playHeaders["Session"] = sid
        }
        let playResp = try await sendAuthorizedRequest(
            method: "PLAY",
            uri: baseURL.absoluteString,
            extraHeaders: playHeaders
        )
        guard (200..<300).contains(playResp.statusCode) else {
            throw RTSPClientError.httpStatusError(statusCode: playResp.statusCode, reason: playResp.reasonPhrase)
        }

        startKeepaliveLoop(baseURI: baseURL.absoluteString)
        return sdp
    }

    /// Sends `TEARDOWN` (if requested) and closes all sockets/listeners cleanly.
    public func disconnect(sendTeardown: Bool = true) async {
        isTearingDown = true
        keepaliveTask?.cancel()
        keepaliveTask = nil

        if sendTeardown, isConnected, let sid = sessionID {
            let uri = sanitizedRTSPURI(from: url)
            _ = try? await sendAuthorizedRequest(
                method: "TEARDOWN",
                uri: uri,
                extraHeaders: ["Session": sid]
            )
        }

        isConnected = false
        receiveTask?.cancel()
        receiveTask = nil

        connection?.cancel()
        connection = nil

        for listener in udpListeners {
            listener.cancel()
        }
        udpListeners.removeAll()

        for group in multicastGroups {
            group.cancel()
        }
        multicastGroups.removeAll()

        if let waiter = pendingResponseWaiter {
            pendingResponseWaiter = nil
            waiter.resume(throwing: RTSPClientError.disconnected)
        }
    }

    // MARK: - RTSP Request / Auth

    private func sendAuthorizedRequest(
        method: String,
        uri: String,
        extraHeaders: [String: String] = [:]
    ) async throws -> RTSPResponse {
        var headers = extraHeaders
        if let username, !username.isEmpty {
            let pass = password ?? ""
            if authMethod == .basic {
                headers["Authorization"] = HTTPBasicAuth.authorizationHeader(username: username, password: pass)
            } else if let cachedDigest = await digestSession.nextAuthorizationHeader(
                username: username,
                password: pass,
                method: method,
                uri: uri
            ) {
                headers["Authorization"] = cachedDigest
            }
        }

        let response = try await sendSingleRequest(method: method, uri: uri, headers: headers)

        if response.statusCode == 401,
           let username, !username.isEmpty,
           authMethod != .none {
            let challenges = HTTPDigestAuth.parseChallenges(from: response.wwwAuthenticateHeaders)
            if let digest = challenges.compactMap({ item -> DigestChallenge? in
                if case let .digest(d) = item { return d }
                return nil
            }).first, authMethod == .auto || authMethod == .digest {
                await digestSession.updateChallenge(digest)
                if let authValue = await digestSession.nextAuthorizationHeader(
                    username: username,
                    password: password ?? "",
                    method: method,
                    uri: uri
                ) {
                    var retryHeaders = extraHeaders
                    retryHeaders["Authorization"] = authValue
                    let retryResp = try await sendSingleRequest(method: method, uri: uri, headers: retryHeaders)
                    if retryResp.statusCode == 401 {
                        throw RTSPClientError.unauthorized
                    }
                    return retryResp
                }
            } else if let authValue = HTTPDigestAuth.rtspAuthorizationHeader(
                method: method,
                rtspURI: uri,
                wwwAuthenticateHeaders: response.wwwAuthenticateHeaders,
                authMethod: authMethod,
                username: username,
                password: password ?? ""
            ) {
                var retryHeaders = extraHeaders
                retryHeaders["Authorization"] = authValue
                let retryResp = try await sendSingleRequest(method: method, uri: uri, headers: retryHeaders)
                if retryResp.statusCode == 401 {
                    throw RTSPClientError.unauthorized
                }
                return retryResp
            }
            throw RTSPClientError.unauthorized
        }

        return response
    }

    private func sendSingleRequest(
        method: String,
        uri: String,
        headers: [String: String]
    ) async throws -> RTSPResponse {
        guard let conn = connection else {
            throw RTSPClientError.disconnected
        }
        cseq += 1
        var lines = ["\(method) \(uri) RTSP/1.0", "CSeq: \(cseq)", "User-Agent: IPCams/1.0"]
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        let rawRequest = lines.joined(separator: "\r\n") + "\r\n\r\n"
        let payload = Data(rawRequest.utf8)

        try await sendData(payload, on: conn)
        return try await waitForNextResponse()
    }

    private func waitForNextResponse() async throws -> RTSPResponse {
        if !queuedResponses.isEmpty {
            return queuedResponses.removeFirst()
        }

        return try await withThrowingTaskGroup(of: RTSPResponse.self) { group in
            group.addTask {
                try await self.awaitQueuedResponse()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(self.requestTimeout * 1_000_000_000))
                throw RTSPClientError.timeout("RTSP response timeout")
            }
            defer { group.cancelAll() }
            guard let response = try await group.next() else {
                throw RTSPClientError.disconnected
            }
            return response
        }
    }

    private func awaitQueuedResponse() async throws -> RTSPResponse {
        if !queuedResponses.isEmpty {
            return queuedResponses.removeFirst()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !queuedResponses.isEmpty {
                    continuation.resume(returning: queuedResponses.removeFirst())
                    return
                }
                if let existing = self.pendingResponseWaiter {
                    self.pendingResponseWaiter = nil
                    existing.resume(throwing: RTSPClientError.protocolError("Superseded by newer RTSP request"))
                }
                self.pendingResponseWaiter = continuation
            }
        } onCancel: {
            Task {
                await self.cancelPendingResponseWaiter()
            }
        }
    }

    private func cancelPendingResponseWaiter() {
        if let waiter = pendingResponseWaiter {
            pendingResponseWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
    }

    // MARK: - Network.framework Transport

    private func makeNWParameters(useTLS: Bool) -> NWParameters {
        if useTLS {
            let tlsOptions = NWProtocolTLS.Options()
            if tlsPolicy != .modernStrict {
                sec_protocol_options_set_verify_block(
                    tlsOptions.securityProtocolOptions,
                    { _, _, verifyComplete in
                        verifyComplete(true)
                    },
                    networkQueue
                )
            }
            return NWParameters(tls: tlsOptions)
        }
        return .tcp
    }

    private func openConnection(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = RTSPContinuationGate<Void>(continuation)
            let queue = self.networkQueue
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.finish(.success(()))
                case .failed(let error):
                    gate.finish(.failure(RTSPClientError.connectionFailed(error.localizedDescription)))
                case .cancelled:
                    gate.finish(.failure(RTSPClientError.disconnected))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + self.requestTimeout) {
                gate.finish(.failure(RTSPClientError.timeout("TCP connect timeout")))
            }
        }
    }

    private func sendData(_ data: Data, on conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = RTSPContinuationGate<Void>(continuation)
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    gate.finish(.failure(RTSPClientError.connectionFailed(error.localizedDescription)))
                } else {
                    gate.finish(.success(()))
                }
            })
        }
    }

    private func startTCPReceiveLoop(_ conn: NWConnection) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    guard let chunk = try await self?.receiveChunk(on: conn) else { break }
                    guard let self else { break }
                    await self.processIncomingTCPData(chunk)
                } catch {
                    await self?.handleStreamFailure(error)
                    break
                }
            }
        }
    }

    private func receiveChunk(on conn: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            let gate = RTSPContinuationGate<Data?>(continuation)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, isComplete, error in
                if let error {
                    gate.finish(.failure(error))
                } else if let content, !content.isEmpty {
                    gate.finish(.success(content))
                } else if isComplete {
                    gate.finish(.success(nil))
                } else {
                    gate.finish(.success(Data()))
                }
            }
        }
    }

    private func processIncomingTCPData(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        framer.append(chunk)
        do {
            while let frame = try framer.nextFrame() {
                switch frame {
                case .response(let response):
                    if let waiter = pendingResponseWaiter {
                        pendingResponseWaiter = nil
                        waiter.resume(returning: response)
                    } else {
                        queuedResponses.append(response)
                    }
                case .interleaved(let channel, let payload):
                    // Even channels carry RTP, odd channels carry RTCP
                    if channel % 2 == 0 {
                        let kind = channelKinds[channel]
                        depacketizer.ingestRTPPacket(payload, trackHint: kind)
                    }
                }
            }
        } catch {
            handleStreamFailure(error)
        }
    }

    private func handleStreamFailure(_ error: Error) {
        if let waiter = pendingResponseWaiter {
            pendingResponseWaiter = nil
            waiter.resume(throwing: error)
        }
        if !isTearingDown {
            isConnected = false
            disconnectHandler?(error)
        }
    }

    // MARK: - UDP & Multicast Listeners

    private func startUDPListener(trackKind: SDPMediaKind) async throws -> UInt16 {
        let listener = try NWListener(using: .udp, on: .any)
        let depack = self.depacketizer
        let queue = self.networkQueue

        listener.newConnectionHandler = { incoming in
            incoming.start(queue: queue)
            Self.receiveUDPLoop(connection: incoming, depacketizer: depack, trackKind: trackKind)
        }

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = RTSPContinuationGate<UInt16>(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue {
                        gate.finish(.success(port))
                    } else {
                        gate.finish(.failure(RTSPClientError.connectionFailed("UDP listener missing port")))
                    }
                case .failed(let err):
                    gate.finish(.failure(RTSPClientError.connectionFailed(err.localizedDescription)))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        udpListeners.append(listener)
        return boundPort
    }

    private nonisolated static func receiveUDPLoop(
        connection: NWConnection,
        depacketizer: RTPDepacketizer,
        trackKind: SDPMediaKind
    ) {
        connection.receiveMessage { content, _, _, error in
            if let content, !content.isEmpty {
                depacketizer.ingestRTPPacket(content, trackHint: trackKind)
            }
            if error == nil {
                receiveUDPLoop(connection: connection, depacketizer: depacketizer, trackKind: trackKind)
            }
        }
    }

    private func startMulticastGroup(address: String, port: UInt16, trackKind: SDPMediaKind) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw RTSPClientError.invalidURL("Invalid multicast port \(port)")
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(address), port: nwPort)
        let group = try NWMulticastGroup(for: [endpoint])
        let connectionGroup = NWConnectionGroup(with: group, using: .udp)
        let depack = self.depacketizer
        let queue = self.networkQueue

        connectionGroup.setReceiveHandler(maximumMessageSize: 65536, rejectOversizedMessages: false) { _, content, _ in
            if let content, !content.isEmpty {
                depack.ingestRTPPacket(content, trackHint: trackKind)
            }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = RTSPContinuationGate<Void>(continuation)
            connectionGroup.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.finish(.success(()))
                case .failed(let err):
                    gate.finish(.failure(RTSPClientError.connectionFailed(err.localizedDescription)))
                default:
                    break
                }
            }
            connectionGroup.start(queue: queue)
        }
        multicastGroups.append(connectionGroup)
    }

    // MARK: - Keepalive & URI Helpers

    private func startKeepaliveLoop(baseURI: String) {
        keepaliveTask?.cancel()
        let interval = max(10.0, sessionTimeout * 0.75)
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { break }
                await self.sendKeepalive(uri: baseURI)
            }
        }
    }

    private func sendKeepalive(uri: String) async {
        guard isConnected, !isTearingDown else { return }
        var headers: [String: String] = [:]
        if let sessionID {
            headers["Session"] = sessionID
        }
        if let resp = try? await sendAuthorizedRequest(method: "GET_PARAMETER", uri: uri, extraHeaders: headers),
           resp.statusCode == 451 || resp.statusCode == 501 {
            _ = try? await sendAuthorizedRequest(method: "OPTIONS", uri: uri, extraHeaders: headers)
        }
    }

    private func parseInterleavedChannels(from transport: String) -> (rtp: UInt8, rtcp: UInt8)? {
        for part in transport.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed.hasPrefix("interleaved=") {
                let rangeStr = String(trimmed.dropFirst(12))
                let nums = rangeStr.split(separator: "-").compactMap { UInt8($0) }
                if let rtp = nums.first {
                    let rtcp = nums.count > 1 ? nums[1] : (rtp &+ 1)
                    return (rtp, rtcp)
                }
            }
        }
        return nil
    }

    private func sanitizedRTSPURI(from url: URL) -> String {
        sanitizedURL(from: url).absoluteString
    }

    private func sanitizedURL(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.user = nil
        components.password = nil
        return components.url ?? url
    }
}
