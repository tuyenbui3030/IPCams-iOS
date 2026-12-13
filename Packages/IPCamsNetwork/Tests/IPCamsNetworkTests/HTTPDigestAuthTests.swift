import CryptoKit
import Foundation
import IPCamsCore
import XCTest
@testable import IPCamsNetwork

final class HTTPDigestAuthTests: XCTestCase {
    func testParseRFC2617ChallengeAndComputeExpectedMD5Response() throws {
        // Classic RFC 2617 Section 3.5 example vector
        let header = """
        Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41"
        """
        let challenge = try HTTPDigestAuth.parseChallenge(header)

        XCTAssertEqual(challenge.realm, "testrealm@host.com")
        XCTAssertEqual(challenge.nonce, "dcd98b7102dd2f0e8b11d0f600bfb0c093")
        XCTAssertEqual(challenge.opaque, "5ccc069c403ebaf9f0171e9517f40e41")
        XCTAssertEqual(challenge.qopOptions, ["auth", "auth-int"])
        XCTAssertEqual(challenge.algorithm, .md5)
        XCTAssertFalse(challenge.stale)
        XCTAssertEqual(challenge.preferredQOP, .auth)

        let authHeader = HTTPDigestAuth.authorizationHeader(
            challenge: challenge,
            username: "Mufasa",
            password: "Circle Of Life",
            method: "GET",
            uri: "/dir/index.html",
            nc: 1,
            cnonce: "0a4f113b"
        )

        XCTAssertTrue(authHeader.hasPrefix("Digest "))
        XCTAssertTrue(authHeader.contains(#"response="6629fae49393a05397450978507c4ef1""#))
        XCTAssertTrue(authHeader.contains(#"nc=00000001"#))
        XCTAssertTrue(authHeader.contains(#"cnonce="0a4f113b""#))
        XCTAssertTrue(authHeader.contains(#"qop=auth"#))
        XCTAssertTrue(authHeader.contains(#"opaque="5ccc069c403ebaf9f0171e9517f40e41""#))
    }

    func testParseRFC7616SHA256ChallengeAndVerifyResponse() throws {
        let header = """
        Digest realm="IPCamera", nonce="7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v", algorithm=SHA-256, qop="auth", stale=true, userhash=false
        """
        let challenge = try HTTPDigestAuth.parseChallenge(header)

        XCTAssertEqual(challenge.realm, "IPCamera")
        XCTAssertEqual(challenge.algorithm, .sha256)
        XCTAssertTrue(challenge.stale)
        XCTAssertFalse(challenge.userhash)

        let cnonce = "f2/wE4q74E6zIJEt"
        let authHeader = HTTPDigestAuth.authorizationHeader(
            challenge: challenge,
            username: "admin",
            password: "secret",
            method: "DESCRIBE",
            uri: "rtsp://192.168.1.50:554/stream1",
            nc: 1,
            cnonce: cnonce
        )

        // Independent SHA-256 verification
        let ha1 = sha256Hex("admin:IPCamera:secret")
        let ha2 = sha256Hex("DESCRIBE:rtsp://192.168.1.50:554/stream1")
        let expected = sha256Hex("\(ha1):\(challenge.nonce):00000001:\(cnonce):auth:\(ha2)")

        XCTAssertTrue(authHeader.contains(#"algorithm=SHA-256"#))
        XCTAssertTrue(authHeader.contains(#"response="\#(expected)""#))
    }

    func testMD5SessAndLegacyNoQOPModes() throws {
        let sessChallenge = try HTTPDigestAuth.parseChallenge(
            #"Digest realm="cam", nonce="n123", algorithm=MD5-sess, qop="auth""#
        )
        let cnonce = "deadbeef"
        let sessHeader = HTTPDigestAuth.authorizationHeader(
            challenge: sessChallenge,
            username: "user",
            password: "pw",
            method: "GET",
            uri: "/snap.jpg",
            nc: 2,
            cnonce: cnonce
        )

        let baseHA1 = md5Hex("user:cam:pw")
        let sessHA1 = md5Hex("\(baseHA1):n123:\(cnonce)")
        let ha2 = md5Hex("GET:/snap.jpg")
        let expectedSess = md5Hex("\(sessHA1):n123:00000002:\(cnonce):auth:\(ha2)")
        XCTAssertTrue(sessHeader.contains(#"response="\#(expectedSess)""#))
        XCTAssertTrue(sessHeader.contains(#"nc=00000002"#))

        // RFC 2069 legacy mode (no qop)
        let legacyChallenge = try HTTPDigestAuth.parseChallenge(#"Digest realm="legacy", nonce="abc""#)
        XCTAssertNil(legacyChallenge.preferredQOP)
        let legacyHeader = HTTPDigestAuth.authorizationHeader(
            challenge: legacyChallenge,
            username: "root",
            password: "pass",
            method: "PLAY",
            uri: "rtsp://10.0.0.5/live"
        )
        let legacyExpected = md5Hex("\(md5Hex("root:legacy:pass")):abc:\(md5Hex("PLAY:rtsp://10.0.0.5/live"))")
        XCTAssertTrue(legacyHeader.contains(#"response="\#(legacyExpected)""#))
        XCTAssertFalse(legacyHeader.contains("qop="))
        XCTAssertFalse(legacyHeader.contains("nc="))
    }

    func testMultipleWWWAuthenticateSchemesAndAuthMethodRouting() {
        let combined = #"Basic realm="Camera", Digest realm="Camera", nonce="xyz987", qop="auth", algorithm=SHA-256"#
        let challenges = HTTPDigestAuth.parseChallenges(from: combined)
        XCTAssertEqual(challenges.count, 2)

        let autoHeader = HTTPDigestAuth.authorizationHeader(
            for: .auto,
            wwwAuthenticateHeaders: [combined],
            username: "admin",
            password: "123",
            method: "GET",
            uri: "/onvif/device_service",
            cnonce: "11223344"
        )
        XCTAssertNotNil(autoHeader)
        XCTAssertTrue(autoHeader?.hasPrefix("Digest ") == true)

        let basicHeader = HTTPDigestAuth.authorizationHeader(
            for: .basic,
            wwwAuthenticateHeaders: [combined],
            username: "admin",
            password: "123",
            method: "GET",
            uri: "/"
        )
        XCTAssertEqual(basicHeader, "Basic YWRtaW46MTIz")

        let noneHeader = HTTPDigestAuth.authorizationHeader(
            for: .none,
            wwwAuthenticateHeaders: [combined],
            username: "admin",
            password: "123",
            method: "GET",
            uri: "/"
        )
        XCTAssertNil(noneHeader)
    }

    func testDigestAuthSessionIncrementsNonceCountAndResetsOnNewNonce() async throws {
        let session = DigestAuthSession()
        let first = try HTTPDigestAuth.parseChallenge(#"Digest realm="cam", nonce="n1", qop="auth""#)
        await session.updateChallenge(first)

        let h1 = await session.nextAuthorizationHeader(
            username: "admin",
            password: "pw",
            method: "DESCRIBE",
            uri: "rtsp://192.168.1.10/stream"
        )
        let h2 = await session.nextAuthorizationHeader(
            username: "admin",
            password: "pw",
            method: "SETUP",
            uri: "rtsp://192.168.1.10/stream/track1"
        )
        XCTAssertTrue(h1?.contains("nc=00000001") == true)
        XCTAssertTrue(h2?.contains("nc=00000002") == true)

        let second = try HTTPDigestAuth.parseChallenge(#"Digest realm="cam", nonce="n2", qop="auth""#)
        await session.updateChallenge(second)
        let h3 = await session.nextAuthorizationHeader(
            username: "admin",
            password: "pw",
            method: "PLAY",
            uri: "rtsp://192.168.1.10/stream"
        )
        XCTAssertTrue(h3?.contains("nc=00000001") == true)
        XCTAssertTrue(h3?.contains(#"nonce="n2""#) == true)
    }

    func testImouDahuaChallengeWithoutAlgorithmOmitsMD5WhileKeepingSHA256() throws {
        // Imou / Dahua RTSP servers omit `algorithm` in WWW-Authenticate and reject explicit `algorithm=MD5`.
        let dahuaHeader = #"Digest realm="Login to 1A2B3C4D", nonce="d8e9f01234567890", qop="auth""#
        let dahuaChallenge = try HTTPDigestAuth.parseChallenge(dahuaHeader)
        XCTAssertEqual(dahuaChallenge.algorithm, .md5)
        XCTAssertNil(dahuaChallenge.rawParameters["algorithm"])

        let dahuaAuth = HTTPDigestAuth.authorizationHeader(
            challenge: dahuaChallenge,
            username: "admin",
            password: "SafetyCode123",
            method: "DESCRIBE",
            uri: "rtsp://192.168.1.50:554/cam/realmonitor?channel=1&subtype=0",
            nc: 1,
            cnonce: "aabbccdd"
        )
        XCTAssertFalse(dahuaAuth.contains("algorithm="))
        XCTAssertTrue(dahuaAuth.contains(#"realm="Login to 1A2B3C4D""#))
        XCTAssertTrue(dahuaAuth.contains(#"response=""#))

        // Explicit algorithm=MD5 in challenge preserves algorithm=MD5 in header.
        let explicitMD5Header = #"Digest realm="cam", nonce="n1", algorithm=MD5, qop="auth""#
        let explicitMD5Challenge = try HTTPDigestAuth.parseChallenge(explicitMD5Header)
        let explicitMD5Auth = HTTPDigestAuth.authorizationHeader(
            challenge: explicitMD5Challenge,
            username: "admin",
            password: "pw",
            method: "DESCRIBE",
            uri: "rtsp://192.168.1.50:554/stream1",
            nc: 1,
            cnonce: "11223344"
        )
        XCTAssertTrue(explicitMD5Auth.contains("algorithm=MD5"))

        // Explicit SHA-256 continues to emit algorithm=SHA-256.
        let sha256Header = #"Digest realm="cam", nonce="n2", algorithm=SHA-256, qop="auth""#
        let sha256Challenge = try HTTPDigestAuth.parseChallenge(sha256Header)
        let sha256Auth = HTTPDigestAuth.authorizationHeader(
            challenge: sha256Challenge,
            username: "admin",
            password: "pw",
            method: "DESCRIBE",
            uri: "rtsp://192.168.1.50:554/stream1",
            nc: 1,
            cnonce: "11223344"
        )
        XCTAssertTrue(sha256Auth.contains("algorithm=SHA-256"))
    }

    // MARK: - Helpers

    private func md5Hex(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
