import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

/// Errors thrown by `PairingURI` and `LANTransferCrypto`.
public enum LANTransferCryptoError: Error, Sendable, Equatable {
    case invalidSessionIDLength
    case invalidKeyLength
    case invalidPacketTooShort
    case sessionIDMismatch
    case authenticationFailed
    case invalidURI
}

/// Parsed representation of `ipcams://pair?v=1&host=...&port=...&sid=...&key=<base64url>`.
public struct PairingURI: Codable, Sendable, Equatable {
    public static let scheme = "ipcams"
    public static let hostAction = "pair"
    public static let requiredSessionIDBytes = 16
    public static let validKeyByteLengths: Set<Int> = [16, 24, 32]

    public let version: Int
    public let host: String
    public let port: Int
    public let sessionID: Data
    public let keyData: Data

    public init(
        version: Int = 1,
        host: String,
        port: Int,
        sessionID: Data,
        keyData: Data
    ) throws {
        guard version >= 1, !host.isEmpty, (1...65535).contains(port) else {
            throw LANTransferCryptoError.invalidURI
        }
        guard sessionID.count == Self.requiredSessionIDBytes else {
            throw LANTransferCryptoError.invalidSessionIDLength
        }
        guard Self.validKeyByteLengths.contains(keyData.count) else {
            throw LANTransferCryptoError.invalidKeyLength
        }
        self.version = version
        self.host = host
        self.port = port
        self.sessionID = sessionID
        self.keyData = keyData
    }

    public init(uriString: String) throws {
        guard let components = URLComponents(string: uriString),
              components.scheme?.lowercased() == Self.scheme,
              components.host?.lowercased() == Self.hostAction,
              let queryItems = components.queryItems else {
            throw LANTransferCryptoError.invalidURI
        }

        var params: [String: String] = [:]
        for item in queryItems {
            if let value = item.value {
                params[item.name] = value
            }
        }

        guard let versionString = params["v"],
              let version = Int(versionString),
              let host = params["host"],
              let portString = params["port"],
              let port = Int(portString),
              let sidString = params["sid"],
              let keyString = params["key"],
              let sessionID = Self.decodeSessionID(sidString),
              let keyData = Self.decodeBase64URL(keyString) else {
            throw LANTransferCryptoError.invalidURI
        }

        try self.init(
            version: version,
            host: host,
            port: port,
            sessionID: sessionID,
            keyData: keyData
        )
    }

    public var uriString: String {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.hostAction
        components.queryItems = [
            URLQueryItem(name: "v", value: String(version)),
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "sid", value: Self.encodeBase64URL(sessionID)),
            URLQueryItem(name: "key", value: Self.encodeBase64URL(keyData))
        ]
        return components.string ?? ""
    }

    public static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeBase64URL(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    private static func decodeSessionID(_ string: String) -> Data? {
        if let decoded = decodeBase64URL(string), decoded.count == requiredSessionIDBytes {
            return decoded
        }
        // Also accept 32-character hex-encoded 16-byte session IDs.
        if string.count == requiredSessionIDBytes * 2 {
            var bytes = Data(capacity: requiredSessionIDBytes)
            var index = string.startIndex
            while index < string.endIndex {
                let nextIndex = string.index(index, offsetBy: 2)
                guard let byte = UInt8(string[index..<nextIndex], radix: 16) else {
                    return nil
                }
                bytes.append(byte)
                index = nextIndex
            }
            return bytes
        }
        return nil
    }
}

/// AES-GCM AEAD wire encryption for LAN QR configuration transfer.
///
/// Wire packet layout: `[sessionID(16B) || nonce(12B) || ciphertext || tag(16B)]`.
public struct LANTransferCrypto: Sendable {
    public static let sessionIDLength = 16
    public static let nonceLength = 12
    public static let tagLength = 16
    public static let minimumPacketLength = sessionIDLength + nonceLength + tagLength
    public static let maxResponseBytes = 4096

    public let sessionID: Data
    private let keyData: Data

    public init(sessionID: Data, keyData: Data) throws {
        guard sessionID.count == Self.sessionIDLength else {
            throw LANTransferCryptoError.invalidSessionIDLength
        }
        guard PairingURI.validKeyByteLengths.contains(keyData.count) else {
            throw LANTransferCryptoError.invalidKeyLength
        }
        self.sessionID = sessionID
        self.keyData = keyData
    }

    public init(pairingURI: PairingURI) throws {
        try self.init(sessionID: pairingURI.sessionID, keyData: pairingURI.keyData)
    }

    /// Generates a cryptographically random 16-byte session ID.
    public static func generateSessionID() -> Data {
        randomBytes(count: sessionIDLength)
    }

    /// Generates a cryptographically random 32-byte AES-256 symmetric key.
    public static func generateKeyData() -> Data {
        randomBytes(count: 32)
    }

    /// Encrypts `plaintext` using AES-GCM with a fresh 12-byte random nonce and `Data(endpoint.utf8)` as AAD.
    public func encrypt(_ plaintext: Data, endpoint: String) throws -> Data {
        #if canImport(CryptoKit)
        let nonceBytes = Self.randomBytes(count: Self.nonceLength)
        let nonce: AES.GCM.Nonce
        do {
            nonce = try AES.GCM.Nonce(data: nonceBytes)
        } catch {
            throw LANTransferCryptoError.authenticationFailed
        }

        let symmetricKey = SymmetricKey(data: keyData)
        let aad = Data(endpoint.utf8)

        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.seal(plaintext, using: symmetricKey, nonce: nonce, authenticating: aad)
        } catch {
            throw LANTransferCryptoError.authenticationFailed
        }

        var packet = Data(capacity: Self.minimumPacketLength + sealedBox.ciphertext.count)
        packet.append(sessionID)
        packet.append(contentsOf: nonce)
        packet.append(sealedBox.ciphertext)
        packet.append(sealedBox.tag)
        return packet
        #else
        throw LANTransferCryptoError.authenticationFailed
        #endif
    }

    /// Decrypts a wire packet and verifies its session ID, AES-GCM tag, and endpoint AAD.
    public func decrypt(_ packet: Data, endpoint: String) throws -> Data {
        guard packet.count >= Self.minimumPacketLength else {
            throw LANTransferCryptoError.invalidPacketTooShort
        }

        let sidEnd = Self.sessionIDLength
        let nonceEnd = sidEnd + Self.nonceLength
        let tagStart = packet.count - Self.tagLength

        let packetSessionID = packet[0..<sidEnd]
        guard packetSessionID == sessionID else {
            throw LANTransferCryptoError.sessionIDMismatch
        }

        #if canImport(CryptoKit)
        let nonceBytes = packet[sidEnd..<nonceEnd]
        let ciphertext = packet[nonceEnd..<tagStart]
        let tag = packet[tagStart..<packet.count]

        let symmetricKey = SymmetricKey(data: keyData)
        let aad = Data(endpoint.utf8)

        do {
            let nonce = try AES.GCM.Nonce(data: nonceBytes)
            let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(sealedBox, using: symmetricKey, authenticating: aad)
        } catch {
            throw LANTransferCryptoError.authenticationFailed
        }
        #else
        throw LANTransferCryptoError.authenticationFailed
        #endif
    }

    /// Encrypts a response payload using `"\(endpoint)-response"` as AAD.
    public func encryptResponse(_ plaintext: Data, endpoint: String) throws -> Data {
        try encrypt(plaintext, endpoint: "\(endpoint)-response")
    }

    /// Decrypts a response packet using `"\(endpoint)-response"` as AAD.
    public func decryptResponse(_ packet: Data, endpoint: String) throws -> Data {
        try decrypt(packet, endpoint: "\(endpoint)-response")
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        #if canImport(Security)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        #endif
        var rng = SystemRandomNumberGenerator()
        for index in 0..<count {
            bytes[index] = UInt8.random(in: 0...UInt8.max, using: &rng)
        }
        return Data(bytes)
    }
}
