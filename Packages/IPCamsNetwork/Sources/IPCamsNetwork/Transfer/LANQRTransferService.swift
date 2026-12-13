import CryptoKit
import Darwin
import Foundation
import IPCamsCore
import Network
import Security

/// Errors thrown by `LANQRTransferServer` and `LANQRTransferClient`.
public enum LANQRTransferError: Error, Sendable, Equatable {
    case noActiveWiFiInterface
    case listenerFailed(String)
    case invalidRequest(String)
    case payloadTooLarge(received: Int, limit: Int)
    case unauthorized(String)
    case httpError(statusCode: Int, message: String?)
    case redirectBlocked(location: String?)
    case invalidResponse(String)
    case cryptoError(LANTransferCryptoError)
}

/// Payload limits enforced by LAN QR Transfer HTTP endpoints.
public enum LANQRTransferLimits: Sendable {
    public static let handshakeEndpoint = "handshake"
    public static let cameraBundleEndpoint = "bundle"

    /// 4 KB limit for pairing/handshake exchanges.
    public static let handshakeMaxBytes = 4096
    /// 512 KB limit for encrypted camera configuration bundles.
    public static let bundleMaxBytes = 512 * 1024

    public static func defaultMaxBytes(for endpoint: String) -> Int {
        switch endpoint.lowercased() {
        case handshakeEndpoint:
            return handshakeMaxBytes
        default:
            return bundleMaxBytes
        }
    }
}

/// Callback invoked by `LANQRTransferServer` after decrypting and authenticating an incoming `/v1/<endpoint>` request.
/// Returns plaintext response bytes which the server encrypts with AAD `"\(endpoint)-response"`.
public typealias LANQRTransferRequestHandler = @Sendable (_ endpoint: String, _ requestPlaintext: Data) async throws -> Data

/// Parsed HTTP/1.1 request head used by `LANQRTransferServer`.
public struct LANHTTPRequestHead: Sendable, Equatable {
    public let method: String
    public let path: String
    public let endpoint: String
    public let contentLength: Int

    public init(method: String, path: String, endpoint: String, contentLength: Int) {
        self.method = method
        self.path = path
        self.endpoint = endpoint
        self.contentLength = contentLength
    }
}

private final class SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) {
        self.value = value
    }
}

private final class ListenerStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let continuation: CheckedContinuation<PairingURI, Error>

    init(_ continuation: CheckedContinuation<PairingURI, Error>) {
        self.continuation = continuation
    }

    func succeed(_ value: PairingURI) {
        lock.lock()
        let shouldResume = !completed
        completed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(returning: value)
        }
    }

    func fail(_ error: Error) {
        lock.lock()
        let shouldResume = !completed
        completed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(throwing: error)
        }
    }
}

/// Lightweight local HTTP/1.1 server built on `NWListener` for encrypted LAN QR camera transfers.
///
/// Listens on an ephemeral port on the local Wi-Fi IP, accepts `POST /v1/<endpoint>`,
/// decrypts bodies with `LANTransferCrypto` (AAD = `<endpoint>`), and encrypts responses
/// with `LANTransferCrypto` (AAD = `<endpoint>-response`).
public final class LANQRTransferServer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.ipcams.network.lan-qr-server", qos: .userInitiated)
    private let maxPayloadOverrides: [String: Int]
    private let handler: LANQRTransferRequestHandler

    private var listener: NWListener?
    private var crypto: LANTransferCrypto?
    private var activePairingURI: PairingURI?

    public init(
        maxPayloadOverrides: [String: Int] = [:],
        handler: @escaping LANQRTransferRequestHandler
    ) {
        self.maxPayloadOverrides = maxPayloadOverrides
        self.handler = handler
    }

    deinit {
        stop()
    }

    public var pairingURI: PairingURI? {
        lock.lock()
        defer { lock.unlock() }
        return activePairingURI
    }

    /// Starts the `NWListener` on an ephemeral TCP port bound to the local Wi-Fi interface IP.
    public func start(
        hostOverride: String? = nil,
        port: UInt16 = 0,
        sessionID: Data? = nil,
        keyData: Data? = nil
    ) async throws -> PairingURI {
        let host = try hostOverride ?? Self.discoverLocalWiFiIPv4Address()
        let resolvedSessionID = sessionID ?? Self.randomBytes(count: 16)
        let resolvedKeyData = keyData ?? Self.randomBytes(count: 32)
        let transferCrypto = try LANTransferCrypto(sessionID: resolvedSessionID, keyData: resolvedKeyData)

        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: .tcp, on: nwPort)

        lock.lock()
        self.listener?.cancel()
        self.listener = listener
        self.crypto = transferCrypto
        lock.unlock()

        return try await withCheckedThrowingContinuation { continuation in
            let gate = ListenerStartGate(continuation)

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let assignedPort = listener.port?.rawValue else {
                        gate.fail(LANQRTransferError.listenerFailed("Missing ephemeral port after ready"))
                        return
                    }
                    do {
                        let uri = try PairingURI(
                            version: 1,
                            host: host,
                            port: Int(assignedPort),
                            sessionID: resolvedSessionID,
                            keyData: resolvedKeyData
                        )
                        self?.lock.lock()
                        self?.activePairingURI = uri
                        self?.lock.unlock()
                        gate.succeed(uri)
                    } catch {
                        gate.fail(error)
                    }
                case let .failed(error):
                    gate.fail(LANQRTransferError.listenerFailed(error.localizedDescription))
                case .cancelled:
                    gate.fail(LANQRTransferError.listenerFailed("Listener cancelled before becoming ready"))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection, crypto: transferCrypto)
            }

            listener.start(queue: queue)
        }
    }

    /// Stops the listener and clears session state.
    public func stop() {
        lock.lock()
        let currentListener = listener
        listener = nil
        activePairingURI = nil
        crypto = nil
        lock.unlock()
        currentListener?.cancel()
    }

    // MARK: - Connection Handling

    private func handleIncomingConnection(_ connection: NWConnection, crypto: LANTransferCrypto) {
        connection.start(queue: queue)
        receiveHead(on: connection, accumulated: Data(), crypto: crypto)
    }

    private func receiveHead(on connection: NWConnection, accumulated: Data, crypto: LANTransferCrypto) {
        let headerLimit = 16 * 1024
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let chunk {
                buffer.append(chunk)
            }

            let separator = Data("\r\n\r\n".utf8)
            if let range = buffer.range(of: separator) {
                let headData = buffer[..<range.lowerBound]
                let remainingBody = Data(buffer[range.upperBound...])
                self.processHead(
                    headData: Data(headData),
                    initialBody: remainingBody,
                    connection: connection,
                    crypto: crypto
                )
                return
            }

            if buffer.count > headerLimit {
                self.sendErrorResponse(status: 431, message: "Request Header Fields Too Large", on: connection)
                return
            }

            if isComplete {
                self.sendErrorResponse(status: 400, message: "Incomplete HTTP Request", on: connection)
                return
            }

            self.receiveHead(on: connection, accumulated: buffer, crypto: crypto)
        }
    }

    private func processHead(
        headData: Data,
        initialBody: Data,
        connection: NWConnection,
        crypto: LANTransferCrypto
    ) {
        let parsedHead: LANHTTPRequestHead
        do {
            parsedHead = try Self.parseHTTPRequestHead(headData)
        } catch let error as LANQRTransferError {
            switch error {
            case .invalidRequest(let msg) where msg.contains("Method"):
                sendErrorResponse(status: 405, message: msg, on: connection)
            case .invalidRequest(let msg) where msg.contains("Route"):
                sendErrorResponse(status: 404, message: msg, on: connection)
            default:
                sendErrorResponse(status: 400, message: "Bad Request", on: connection)
            }
            return
        } catch {
            sendErrorResponse(status: 400, message: "Bad Request", on: connection)
            return
        }

        let maxLimit = maxPayloadOverrides[parsedHead.endpoint]
            ?? LANQRTransferLimits.defaultMaxBytes(for: parsedHead.endpoint)

        guard parsedHead.contentLength <= maxLimit else {
            sendErrorResponse(
                status: 413,
                message: "Payload Too Large (limit \(maxLimit) bytes)",
                on: connection
            )
            return
        }

        guard initialBody.count <= maxLimit else {
            sendErrorResponse(
                status: 413,
                message: "Payload Too Large (limit \(maxLimit) bytes)",
                on: connection
            )
            return
        }

        if initialBody.count >= parsedHead.contentLength {
            let body = Data(initialBody.prefix(parsedHead.contentLength))
            handleAuthenticatedPayload(head: parsedHead, body: body, connection: connection, crypto: crypto)
        } else {
            receiveRemainingBody(
                head: parsedHead,
                accumulated: initialBody,
                maxLimit: maxLimit,
                connection: connection,
                crypto: crypto
            )
        }
    }

    private func receiveRemainingBody(
        head: LANHTTPRequestHead,
        accumulated: Data,
        maxLimit: Int,
        connection: NWConnection,
        crypto: LANTransferCrypto
    ) {
        let remaining = head.contentLength - accumulated.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 32768)) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let chunk {
                buffer.append(chunk)
            }

            if buffer.count > maxLimit || buffer.count > head.contentLength {
                if buffer.count > maxLimit {
                    self.sendErrorResponse(status: 413, message: "Payload Too Large", on: connection)
                    return
                }
            }

            if buffer.count >= head.contentLength {
                let exactBody = Data(buffer.prefix(head.contentLength))
                self.handleAuthenticatedPayload(head: head, body: exactBody, connection: connection, crypto: crypto)
                return
            }

            if isComplete {
                self.sendErrorResponse(status: 400, message: "Truncated Request Body", on: connection)
                return
            }

            self.receiveRemainingBody(
                head: head,
                accumulated: buffer,
                maxLimit: maxLimit,
                connection: connection,
                crypto: crypto
            )
        }
    }

    private func handleAuthenticatedPayload(
        head: LANHTTPRequestHead,
        body: Data,
        connection: NWConnection,
        crypto: LANTransferCrypto
    ) {
        let requestPlaintext: Data
        do {
            requestPlaintext = try crypto.decrypt(body, endpoint: head.endpoint)
        } catch {
            sendErrorResponse(status: 403, message: "AEAD Verification Failed", on: connection)
            return
        }

        let connBox = SendableBox(connection)
        Task {
            do {
                let responsePlaintext = try await handler(head.endpoint, requestPlaintext)
                let encryptedResponse = try crypto.encrypt(
                    responsePlaintext,
                    endpoint: "\(head.endpoint)-response"
                )
                let frame = Self.buildHTTPResponse(statusCode: 200, reason: "OK", body: encryptedResponse)
                connBox.value.send(content: frame, completion: .contentProcessed { _ in
                    connBox.value.cancel()
                })
            } catch {
                self.sendErrorResponse(status: 500, message: "Handler Error", on: connBox.value)
            }
        }
    }

    private func sendErrorResponse(status: Int, message: String, on connection: NWConnection) {
        let body = Data(message.utf8)
        let frame = Self.buildHTTPResponse(
            statusCode: status,
            reason: message,
            contentType: "text/plain; charset=utf-8",
            body: body
        )
        connection.send(content: frame, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - HTTP Framing Helpers

    public static func parseHTTPRequestHead(_ data: Data) throws -> LANHTTPRequestHead {
        guard let text = String(data: data, encoding: .utf8) else {
            throw LANQRTransferError.invalidRequest("Non-UTF8 HTTP header")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw LANQRTransferError.invalidRequest("Missing HTTP request line")
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            throw LANQRTransferError.invalidRequest("Malformed request line")
        }

        let method = String(parts[0]).uppercased()
        guard method == "POST" else {
            throw LANQRTransferError.invalidRequest("Method Not Allowed: \(method)")
        }

        let rawPath = String(parts[1])
        let cleanPath = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
        guard cleanPath.hasPrefix("/v1/") else {
            throw LANQRTransferError.invalidRequest("Route Not Found: \(cleanPath)")
        }

        let endpoint = String(cleanPath.dropFirst(4))
        guard !endpoint.isEmpty, !endpoint.contains("/") else {
            throw LANQRTransferError.invalidRequest("Route Not Found: \(cleanPath)")
        }

        var contentLength: Int?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if key.caseInsensitiveCompare("Content-Length") == .orderedSame {
                    contentLength = Int(val)
                }
            }
        }

        guard let length = contentLength, length >= 0 else {
            throw LANQRTransferError.invalidRequest("Missing or invalid Content-Length")
        }

        return LANHTTPRequestHead(
            method: method,
            path: cleanPath,
            endpoint: endpoint,
            contentLength: length
        )
    }

    public static func buildHTTPResponse(
        statusCode: Int,
        reason: String,
        contentType: String = "application/octet-stream",
        body: Data
    ) -> Data {
        let header = "HTTP/1.1 \(statusCode) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var frame = Data(header.utf8)
        frame.append(body)
        return frame
    }

    // MARK: - Local Wi-Fi IP Discovery

    public static func discoverLocalWiFiIPv4Address() throws -> String {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            throw LANQRTransferError.noActiveWiFiInterface
        }
        defer { Darwin.freeifaddrs(firstAddr) }

        var fallbackIP: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = Darwin.getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result == 0 {
                    let ip = String(cString: hostname)
                    let ifName = String(cString: current.pointee.ifa_name)
                    if ifName == "en0" {
                        return ip
                    }
                    if fallbackIP == nil && !ifName.hasPrefix("pdp_ip") {
                        fallbackIP = ip
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }

        if let fallbackIP {
            return fallbackIP
        }
        throw LANQRTransferError.noActiveWiFiInterface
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
}

/// Client for LAN QR encrypted HTTP/1.1 transfers with strict redirect blocking,
/// payload size bounds, and AES-GCM AAD verification (`<endpoint>` / `<endpoint>-response`).
public final class LANQRTransferClient: Sendable {
    private let session: URLSession

    public init(timeoutInterval: TimeInterval = 10, session: URLSession? = nil) {
        self.session = session ?? TLSPolicySessionDelegate.makeSession(
            policy: .modernStrict,
            disableRedirects: true,
            timeoutIntervalForRequest: timeoutInterval,
            timeoutIntervalForResource: timeoutInterval * 2,
            ephemeral: true
        )
    }

    /// Sends an encrypted `POST /v1/<endpoint>` request to `pairingURI` and verifies + decrypts the response.
    public func send(
        endpoint: String,
        payload: Data,
        to pairingURI: PairingURI,
        maxRequestBytes: Int? = nil,
        maxResponseBytes: Int? = nil
    ) async throws -> Data {
        let sanitizedEndpoint = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !sanitizedEndpoint.isEmpty, !sanitizedEndpoint.contains("/") else {
            throw LANQRTransferError.invalidRequest("Invalid endpoint: \(endpoint)")
        }

        let requestLimit = maxRequestBytes ?? LANQRTransferLimits.defaultMaxBytes(for: sanitizedEndpoint)
        let responseLimit = maxResponseBytes ?? LANQRTransferLimits.defaultMaxBytes(for: sanitizedEndpoint)

        let crypto: LANTransferCrypto
        let encryptedRequest: Data
        do {
            crypto = try LANTransferCrypto(pairingURI: pairingURI)
            encryptedRequest = try crypto.encrypt(payload, endpoint: sanitizedEndpoint)
        } catch let error as LANTransferCryptoError {
            throw LANQRTransferError.cryptoError(error)
        }

        guard encryptedRequest.count <= requestLimit else {
            throw LANQRTransferError.payloadTooLarge(received: encryptedRequest.count, limit: requestLimit)
        }

        guard let url = URL(string: "http://\(pairingURI.host):\(pairingURI.port)/v1/\(sanitizedEndpoint)") else {
            throw LANQRTransferError.invalidRequest("Unable to build URL from PairingURI")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = encryptedRequest
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LANQRTransferError.invalidResponse("Non-HTTP response")
        }

        if (300 ..< 400).contains(httpResponse.statusCode) {
            let location = httpResponse.value(forHTTPHeaderField: "Location")
            throw LANQRTransferError.redirectBlocked(location: location)
        }

        if httpResponse.expectedContentLength > Int64(responseLimit) {
            throw LANQRTransferError.payloadTooLarge(
                received: Int(httpResponse.expectedContentLength),
                limit: responseLimit
            )
        }

        guard data.count <= responseLimit else {
            throw LANQRTransferError.payloadTooLarge(received: data.count, limit: responseLimit)
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            let msg = String(data: data, encoding: .utf8) ?? "Unauthorized"
            throw LANQRTransferError.unauthorized(msg)
        }

        if httpResponse.statusCode == 413 {
            throw LANQRTransferError.payloadTooLarge(received: encryptedRequest.count, limit: requestLimit)
        }

        guard (200 ..< 300).contains(httpResponse.statusCode) else {
            throw LANQRTransferError.httpError(
                statusCode: httpResponse.statusCode,
                message: String(data: data, encoding: .utf8)
            )
        }

        do {
            return try crypto.decrypt(data, endpoint: "\(sanitizedEndpoint)-response")
        } catch let error as LANTransferCryptoError {
            throw LANQRTransferError.cryptoError(error)
        }
    }

    /// JSON-encoded convenience wrapper around `send(endpoint:payload:to:)`.
    public func exchange<Request: Encodable, Response: Decodable>(
        endpoint: String,
        request: Request,
        responseType: Response.Type = Response.self,
        to pairingURI: PairingURI,
        maxRequestBytes: Int? = nil,
        maxResponseBytes: Int? = nil,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder()
    ) async throws -> Response {
        let encoded = try encoder.encode(request)
        let decrypted = try await send(
            endpoint: endpoint,
            payload: encoded,
            to: pairingURI,
            maxRequestBytes: maxRequestBytes,
            maxResponseBytes: maxResponseBytes
        )
        return try decoder.decode(Response.self, from: decrypted)
    }
}
