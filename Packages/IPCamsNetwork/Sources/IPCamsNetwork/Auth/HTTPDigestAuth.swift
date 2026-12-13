import CryptoKit
import Foundation
import IPCamsCore
import Security

/// Supported HTTP/RTSP Digest Authentication algorithms per RFC 2617 and RFC 7616.
public enum DigestAlgorithm: String, Sendable, Codable, Equatable, CaseIterable {
    case md5 = "MD5"
    case md5Sess = "MD5-sess"
    case sha256 = "SHA-256"
    case sha256Sess = "SHA-256-sess"

    public init?(headerValue: String) {
        let normalized = headerValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "md5":
            self = .md5
        case "md5-sess":
            self = .md5Sess
        case "sha-256", "sha256":
            self = .sha256
        case "sha-256-sess", "sha256-sess":
            self = .sha256Sess
        default:
            return nil
        }
    }

    public var isSessionVariant: Bool {
        self == .md5Sess || self == .sha256Sess
    }
}

/// Supported quality-of-protection (`qop`) modes.
public enum DigestQOP: String, Sendable, Codable, Equatable {
    case auth
    case authInt = "auth-int"
}

/// Parsed HTTP/RTSP `WWW-Authenticate: Digest ...` challenge.
public struct DigestChallenge: Sendable, Equatable {
    public let realm: String
    public let nonce: String
    public let qopOptions: [String]
    public let opaque: String?
    public let algorithm: DigestAlgorithm
    public let stale: Bool
    public let domain: String?
    public let charset: String?
    public let userhash: Bool
    public let rawParameters: [String: String]

    public init(
        realm: String,
        nonce: String,
        qopOptions: [String] = [],
        opaque: String? = nil,
        algorithm: DigestAlgorithm = .md5,
        stale: Bool = false,
        domain: String? = nil,
        charset: String? = nil,
        userhash: Bool = false,
        rawParameters: [String: String] = [:]
    ) {
        self.realm = realm
        self.nonce = nonce
        self.qopOptions = qopOptions
        self.opaque = opaque
        self.algorithm = algorithm
        self.stale = stale
        self.domain = domain
        self.charset = charset
        self.userhash = userhash
        self.rawParameters = rawParameters
    }

    /// Selects the preferred `qop` mode (`auth` preferred over `auth-int`, or `nil` for RFC 2069 legacy).
    public var preferredQOP: DigestQOP? {
        if qopOptions.contains(where: { $0.caseInsensitiveCompare("auth") == .orderedSame }) {
            return .auth
        }
        if qopOptions.contains(where: { $0.caseInsensitiveCompare("auth-int") == .orderedSame }) {
            return .authInt
        }
        return nil
    }
}

/// Parsed challenge from `WWW-Authenticate` (Digest or Basic).
public enum AuthenticationChallenge: Sendable, Equatable {
    case digest(DigestChallenge)
    case basic(realm: String?)
}

/// Errors thrown during HTTP/RTSP authentication header parsing or generation.
public enum HTTPAuthError: Error, Sendable, Equatable {
    case invalidChallengeHeader
    case missingRequiredParameter(String)
    case unsupportedAlgorithm(String)
    case unsupportedQOP(String)
}

/// Helper for HTTP/RTSP Basic Authentication.
public enum HTTPBasicAuth: Sendable {
    public static func authorizationHeader(username: String, password: String) -> String {
        let credentials = "\(username):\(password)"
        let encoded = Data(credentials.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }

    public static func parseBasicRealm(from header: String) -> String? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("basic") else { return nil }
        let rest = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return nil }
        let params = HTTPDigestAuth.parseParameters(rest)
        return params["realm"]
    }
}

/// Full RFC 7616 / RFC 2617 HTTP & RTSP Digest Authentication parser and header generator.
public enum HTTPDigestAuth: Sendable {
    /// Parses one or more `WWW-Authenticate` header lines into ordered authentication challenges.
    public static func parseChallenges(from headerValues: [String]) -> [AuthenticationChallenge] {
        var result: [AuthenticationChallenge] = []
        for value in headerValues {
            result.append(contentsOf: parseChallenges(from: value))
        }
        return result
    }

    /// Parses a single `WWW-Authenticate` header string (which may contain multiple comma-separated schemes).
    public static func parseChallenges(from headerValue: String) -> [AuthenticationChallenge] {
        let segments = splitAuthenticationSchemes(headerValue)
        var challenges: [AuthenticationChallenge] = []

        for segment in segments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("digest ") || lower == "digest" {
                let paramText = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let digest = try? parseDigestParameters(paramText) {
                    challenges.append(.digest(digest))
                }
            } else if lower.hasPrefix("basic ") || lower == "basic" {
                let paramText = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                let params = parseParameters(paramText)
                challenges.append(.basic(realm: params["realm"]))
            }
        }
        return challenges
    }

    /// Parses a `WWW-Authenticate: Digest ...` challenge header string.
    public static func parseChallenge(_ headerValue: String) throws -> DigestChallenge {
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let firstDigest = parseChallenges(from: trimmed).compactMap({ challenge -> DigestChallenge? in
            if case let .digest(digest) = challenge { return digest }
            return nil
        }).first {
            return firstDigest
        }

        let lower = trimmed.lowercased()
        let paramText: String
        if lower.hasPrefix("digest") {
            paramText = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            throw HTTPAuthError.invalidChallengeHeader
        }
        return try parseDigestParameters(paramText)
    }

    /// Generates a RFC 7616 / RFC 2617 `Digest ...` Authorization header value.
    ///
    /// Works identically for HTTP(S) (`GET`, `POST`, etc.) and RTSP (`DESCRIBE`, `SETUP`, `PLAY`, etc.).
    public static func authorizationHeader(
        challenge: DigestChallenge,
        username: String,
        password: String,
        method: String,
        uri: String,
        nc: Int = 1,
        cnonce: String? = nil,
        qopOverride: DigestQOP? = nil,
        entityBody: Data? = nil
    ) -> String {
        let resolvedCNonce = cnonce ?? generateCNonce()
        let resolvedQOP = qopOverride ?? challenge.preferredQOP
        let ncHex = String(format: "%08x", max(1, nc))
        let upperMethod = method.uppercased()

        let ha1Base = hash("\(username):\(challenge.realm):\(password)", algorithm: challenge.algorithm)
        let ha1: String
        if challenge.algorithm.isSessionVariant {
            ha1 = hash("\(ha1Base):\(challenge.nonce):\(resolvedCNonce)", algorithm: challenge.algorithm)
        } else {
            ha1 = ha1Base
        }

        let ha2: String
        if resolvedQOP == .authInt {
            let bodyDigest = hash(entityBody ?? Data(), algorithm: challenge.algorithm)
            ha2 = hash("\(upperMethod):\(uri):\(bodyDigest)", algorithm: challenge.algorithm)
        } else {
            ha2 = hash("\(upperMethod):\(uri)", algorithm: challenge.algorithm)
        }

        let response: String
        if let qop = resolvedQOP {
            response = hash(
                "\(ha1):\(challenge.nonce):\(ncHex):\(resolvedCNonce):\(qop.rawValue):\(ha2)",
                algorithm: challenge.algorithm
            )
        } else {
            response = hash("\(ha1):\(challenge.nonce):\(ha2)", algorithm: challenge.algorithm)
        }

        let headerUsername: String
        if challenge.userhash {
            headerUsername = hash("\(username):\(challenge.realm)", algorithm: challenge.algorithm)
        } else {
            headerUsername = username
        }

        var parts: [String] = [
            "username=\"\(escapeQuoted(headerUsername))\"",
            "realm=\"\(escapeQuoted(challenge.realm))\"",
            "nonce=\"\(escapeQuoted(challenge.nonce))\"",
            "uri=\"\(escapeQuoted(uri))\""
        ]

        if challenge.rawParameters["algorithm"] != nil || challenge.algorithm != .md5 {
            parts.append("algorithm=\(challenge.algorithm.rawValue)")
        }

        parts.append("response=\"\(response)\"")

        if let opaque = challenge.opaque {
            parts.append("opaque=\"\(escapeQuoted(opaque))\"")
        }

        if let qop = resolvedQOP {
            parts.append("qop=\(qop.rawValue)")
            parts.append("nc=\(ncHex)")
            parts.append("cnonce=\"\(escapeQuoted(resolvedCNonce))\"")
        }

        if challenge.userhash {
            parts.append("userhash=true")
        }

        return "Digest " + parts.joined(separator: ", ")
    }

    /// Resolves an Authorization header for an `AuthMethod` against optional `WWW-Authenticate` headers.
    public static func authorizationHeader(
        for authMethod: AuthMethod,
        wwwAuthenticateHeaders: [String],
        username: String,
        password: String,
        method: String,
        uri: String,
        nc: Int = 1,
        cnonce: String? = nil,
        entityBody: Data? = nil
    ) -> String? {
        switch authMethod {
        case .none:
            return nil
        case .basic:
            return HTTPBasicAuth.authorizationHeader(username: username, password: password)
        case .digest:
            let challenges = parseChallenges(from: wwwAuthenticateHeaders)
            guard let digestChallenge = challenges.compactMap({ item -> DigestChallenge? in
                if case let .digest(challenge) = item { return challenge }
                return nil
            }).first else {
                return nil
            }
            return authorizationHeader(
                challenge: digestChallenge,
                username: username,
                password: password,
                method: method,
                uri: uri,
                nc: nc,
                cnonce: cnonce,
                entityBody: entityBody
            )
        case .auto:
            let challenges = parseChallenges(from: wwwAuthenticateHeaders)
            if let digestChallenge = challenges.compactMap({ item -> DigestChallenge? in
                if case let .digest(challenge) = item { return challenge }
                return nil
            }).first {
                return authorizationHeader(
                    challenge: digestChallenge,
                    username: username,
                    password: password,
                    method: method,
                    uri: uri,
                    nc: nc,
                    cnonce: cnonce,
                    entityBody: entityBody
                )
            }
            if challenges.contains(where: {
                if case .basic = $0 { return true }
                return false
            }) {
                return HTTPBasicAuth.authorizationHeader(username: username, password: password)
            }
            return nil
        }
    }

    /// Generates an RTSP request Authorization header (e.g. for `DESCRIBE`, `SETUP`, `PLAY`).
    public static func rtspAuthorizationHeader(
        method: String,
        rtspURI: String,
        wwwAuthenticateHeaders: [String],
        authMethod: AuthMethod = .auto,
        username: String,
        password: String,
        nc: Int = 1,
        cnonce: String? = nil
    ) -> String? {
        authorizationHeader(
            for: authMethod,
            wwwAuthenticateHeaders: wwwAuthenticateHeaders,
            username: username,
            password: password,
            method: method.uppercased(),
            uri: rtspURI,
            nc: nc,
            cnonce: cnonce
        )
    }

    /// Applies an Authorization header directly onto a `URLRequest`.
    public static func applyAuthorization(
        to request: inout URLRequest,
        authMethod: AuthMethod,
        wwwAuthenticateHeaders: [String],
        username: String,
        password: String,
        nc: Int = 1,
        cnonce: String? = nil
    ) {
        let method = request.httpMethod ?? "GET"
        let uri = requestURIPathAndQuery(for: request.url)
        if let header = authorizationHeader(
            for: authMethod,
            wwwAuthenticateHeaders: wwwAuthenticateHeaders,
            username: username,
            password: password,
            method: method,
            uri: uri,
            nc: nc,
            cnonce: cnonce,
            entityBody: request.httpBody
        ) {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
    }

    /// Extracts the RFC 7616 `digest-uri` (path + query) from a URL.
    public static func requestURIPathAndQuery(for url: URL?) -> String {
        guard let url else { return "/" }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery, !query.isEmpty {
                return "\(path)?\(query)"
            }
            return path
        }
        return url.path.isEmpty ? "/" : url.path
    }

    /// Generates a cryptographically random 16-byte hex `cnonce`.
    public static func generateCNonce(byteCount: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: max(8, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0 ... 255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func hash(_ string: String, algorithm: DigestAlgorithm) -> String {
        hash(Data(string.utf8), algorithm: algorithm)
    }

    public static func hash(_ data: Data, algorithm: DigestAlgorithm) -> String {
        switch algorithm {
        case .md5, .md5Sess:
            return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        case .sha256, .sha256Sess:
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    // MARK: - Internal Parsing Helpers

    private static func parseDigestParameters(_ paramText: String) throws -> DigestChallenge {
        let params = parseParameters(paramText)
        guard let realm = params["realm"] else {
            throw HTTPAuthError.missingRequiredParameter("realm")
        }
        guard let nonce = params["nonce"] else {
            throw HTTPAuthError.missingRequiredParameter("nonce")
        }

        let algorithm: DigestAlgorithm
        if let algString = params["algorithm"] {
            guard let parsed = DigestAlgorithm(headerValue: algString) else {
                throw HTTPAuthError.unsupportedAlgorithm(algString)
            }
            algorithm = parsed
        } else {
            algorithm = .md5
        }

        let qopOptions: [String]
        if let qopRaw = params["qop"] {
            qopOptions = qopRaw
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        } else {
            qopOptions = []
        }

        let stale = params["stale"]?.lowercased() == "true"
        let userhash = params["userhash"]?.lowercased() == "true"

        return DigestChallenge(
            realm: realm,
            nonce: nonce,
            qopOptions: qopOptions,
            opaque: params["opaque"],
            algorithm: algorithm,
            stale: stale,
            domain: params["domain"],
            charset: params["charset"],
            userhash: userhash,
            rawParameters: params
        )
    }

    /// Parses comma-separated `key=value` / `key="quoted value"` parameters respecting quoted strings.
    static func parseParameters(_ input: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = input.startIndex

        func skipWhitespaceAndCommas() {
            while index < input.endIndex,
                  input[index] == " " || input[index] == "\t" || input[index] == "," || input[index] == "\r" || input[index] == "\n" {
                index = input.index(after: index)
            }
        }

        while index < input.endIndex {
            skipWhitespaceAndCommas()
            guard index < input.endIndex else { break }

            let keyStart = index
            while index < input.endIndex, input[index] != "=", input[index] != "," {
                index = input.index(after: index)
            }
            let key = input[keyStart ..< index]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            guard index < input.endIndex, input[index] == "=" else {
                if index < input.endIndex {
                    index = input.index(after: index)
                }
                continue
            }
            index = input.index(after: index) // skip '='

            while index < input.endIndex, input[index] == " " || input[index] == "\t" {
                index = input.index(after: index)
            }

            let value: String
            if index < input.endIndex, input[index] == "\"" {
                index = input.index(after: index) // skip opening quote
                var buffer = ""
                var escaped = false
                while index < input.endIndex {
                    let ch = input[index]
                    index = input.index(after: index)
                    if escaped {
                        buffer.append(ch)
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        break
                    } else {
                        buffer.append(ch)
                    }
                }
                value = buffer
            } else {
                let valueStart = index
                while index < input.endIndex, input[index] != "," {
                    index = input.index(after: index)
                }
                value = input[valueStart ..< index].trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if !key.isEmpty {
                result[key] = value
            }
        }

        return result
    }

    private static func splitAuthenticationSchemes(_ header: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        let chars = Array(header)

        for i in chars.indices {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == "," && !inQuotes {
                let remainder = String(chars[(i + 1)...]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if remainder.hasPrefix("digest ") || remainder == "digest" ||
                    remainder.hasPrefix("basic ") || remainder == "basic" {
                    segments.append(current)
                    current = ""
                    continue
                }
            }
            current.append(ch)
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            segments.append(current)
        }
        return segments
    }

    private static func escapeQuoted(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Stateful Digest Authentication session tracking nonce-count (`nc`) across consecutive HTTP or RTSP requests.
public actor DigestAuthSession {
    private var currentChallenge: DigestChallenge?
    private var nonceCount: Int = 0

    public init(initialChallenge: DigestChallenge? = nil) {
        self.currentChallenge = initialChallenge
    }

    public func updateChallenge(_ challenge: DigestChallenge) {
        if currentChallenge?.nonce != challenge.nonce {
            nonceCount = 0
        }
        currentChallenge = challenge
    }

    public func nextAuthorizationHeader(
        username: String,
        password: String,
        method: String,
        uri: String,
        entityBody: Data? = nil
    ) -> String? {
        guard let challenge = currentChallenge else { return nil }
        nonceCount += 1
        return HTTPDigestAuth.authorizationHeader(
            challenge: challenge,
            username: username,
            password: password,
            method: method,
            uri: uri,
            nc: nonceCount,
            entityBody: entityBody
        )
    }

    public func reset() {
        currentChallenge = nil
        nonceCount = 0
    }
}
