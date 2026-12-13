import XCTest
@testable import IPCamsCore

final class LANTransferCryptoTests: XCTestCase {
    func testPairingURIRoundTrip() throws {
        let sessionID = Data(0..<16)
        let keyData = Data(repeating: 0xAB, count: 32)

        let original = try PairingURI(
            version: 1,
            host: "192.168.1.120",
            port: 8443,
            sessionID: sessionID,
            keyData: keyData
        )

        let uriString = original.uriString
        XCTAssertTrue(uriString.hasPrefix("ipcams://pair?"))

        let parsed = try PairingURI(uriString: uriString)
        XCTAssertEqual(parsed, original)
        XCTAssertEqual(parsed.version, 1)
        XCTAssertEqual(parsed.host, "192.168.1.120")
        XCTAssertEqual(parsed.port, 8443)
        XCTAssertEqual(parsed.sessionID, sessionID)
        XCTAssertEqual(parsed.keyData, keyData)
    }

    func testInvalidPairingURIRejected() {
        XCTAssertThrowsError(try PairingURI(uriString: "https://example.com/pair")) { error in
            XCTAssertEqual(error as? LANTransferCryptoError, .invalidURI)
        }
        XCTAssertThrowsError(try PairingURI(uriString: "ipcams://pair?v=1&host=192.168.1.1")) { error in
            XCTAssertEqual(error as? LANTransferCryptoError, .invalidURI)
        }
    }

    #if canImport(CryptoKit)
    func testEncryptDecryptRoundTripAndWireLayout() throws {
        let sessionID = LANTransferCrypto.generateSessionID()
        let keyData = LANTransferCrypto.generateKeyData()
        let pairingURI = try PairingURI(
            host: "192.168.1.25",
            port: 9090,
            sessionID: sessionID,
            keyData: keyData
        )
        let crypto = try LANTransferCrypto(pairingURI: pairingURI)

        let payload = Data("{\"cameras\":[\"front-door\"]}".utf8)
        let packet = try crypto.encrypt(payload, endpoint: "export")

        // Wire format: [sessionID(16B) || nonce(12B) || ciphertext || tag(16B)]
        XCTAssertEqual(packet.count, 16 + 12 + payload.count + 16)
        XCTAssertEqual(Data(packet.prefix(16)), sessionID)

        let decrypted = try crypto.decrypt(packet, endpoint: "export")
        XCTAssertEqual(decrypted, payload)

        // Response AAD uses "<endpoint>-response"
        let responsePacket = try crypto.encryptResponse(payload, endpoint: "export")
        let decryptedResponse = try crypto.decryptResponse(responsePacket, endpoint: "export")
        XCTAssertEqual(decryptedResponse, payload)
    }

    func testWrongEndpointAADRejected() throws {
        let crypto = try LANTransferCrypto(
            sessionID: LANTransferCrypto.generateSessionID(),
            keyData: LANTransferCrypto.generateKeyData()
        )
        let packet = try crypto.encrypt(Data("secret-config".utf8), endpoint: "cameras")

        XCTAssertThrowsError(try crypto.decrypt(packet, endpoint: "settings")) { error in
            XCTAssertEqual(error as? LANTransferCryptoError, .authenticationFailed)
        }

        // Cross-direction replay (using request packet against response AAD) must fail
        XCTAssertThrowsError(try crypto.decryptResponse(packet, endpoint: "cameras")) { error in
            XCTAssertEqual(error as? LANTransferCryptoError, .authenticationFailed)
        }
    }

    func testWrongSessionIDRejected() throws {
        let keyData = LANTransferCrypto.generateKeyData()
        let sender = try LANTransferCrypto(sessionID: Data(repeating: 0x01, count: 16), keyData: keyData)
        let receiver = try LANTransferCrypto(sessionID: Data(repeating: 0x02, count: 16), keyData: keyData)

        let packet = try sender.encrypt(Data("hello".utf8), endpoint: "pair")
        XCTAssertThrowsError(try receiver.decrypt(packet, endpoint: "pair")) { error in
            XCTAssertEqual(error as? LANTransferCryptoError, .sessionIDMismatch)
        }
    }

    func testTamperedCiphertextAndShortPacketRejected() throws {
        let crypto = try LANTransferCrypto(
            sessionID: LANTransferCrypto.generateSessionID(),
            keyData: LANTransferCrypto.generateKeyData()
        )
        var packet = try crypto.encrypt(Data("payload".utf8), endpoint: "export")
        packet[packet.count - 1] ^= 0xFF

        XCTAssertThrowsError(try crypto.decrypt(packet, endpoint: "export")) { error in
            XCTAssertEqual(error as? LANTransferCryptoError, .authenticationFailed)
        }

        XCTAssertThrowsError(try crypto.decrypt(Data(repeating: 0, count: 20), endpoint: "export")) { error in
            XCTAssertEqual(error as? LANTransferCryptoError, .invalidPacketTooShort)
        }
    }
    #endif
}
