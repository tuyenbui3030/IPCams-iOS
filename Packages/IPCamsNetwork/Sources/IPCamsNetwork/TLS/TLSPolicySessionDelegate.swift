import CryptoKit
import Foundation
import IPCamsCore
import Security

/// Metadata extracted from a remote server's leaf TLS certificate for warning / TOFU pinning.
public struct TLSCertificateInfo: Sendable, Equatable, Hashable {
    public let host: String
    public let port: Int
    /// Colon-separated uppercase SHA-256 fingerprint (e.g., `AA:BB:CC:...`).
    public let sha256Fingerprint: String
    /// Lowercase unseparated SHA-256 hex digest.
    public let sha256Hex: String
    public let subjectSummary: String?
    public let isSelfSigned: Bool
    public let trustEvaluationError: String?

    public init(
        host: String,
        port: Int,
        sha256Fingerprint: String,
        sha256Hex: String,
        subjectSummary: String? = nil,
        isSelfSigned: Bool,
        trustEvaluationError: String? = nil
    ) {
        self.host = host
        self.port = port
        self.sha256Fingerprint = sha256Fingerprint
        self.sha256Hex = sha256Hex
        self.subjectSummary = subjectSummary
        self.isSelfSigned = isSelfSigned
        self.trustEvaluationError = trustEvaluationError
    }
}

/// Decision returned by an untrusted / self-signed certificate prompt or TOFU pin verifier.
public enum TLSPolicyTrustDecision: Sendable, Equatable {
    case allow
    case reject
}

/// Callback invoked when `TLSPolicy.allowSelfSigned` (or `.legacy`) encounters an untrusted certificate.
public typealias UntrustedCertificateHandler = @Sendable (TLSCertificateInfo) async -> TLSPolicyTrustDecision

/// Thread-safe Trust-On-First-Use (TOFU) SHA-256 fingerprint store.
public actor TOFUFingerprintStore {
    private var pins: [String: String] = [:]

    public init(initialPins: [String: String] = [:]) {
        self.pins = initialPins
    }

    public static func endpointKey(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    public func pinnedFingerprint(host: String, port: Int) -> String? {
        pins[Self.endpointKey(host: host, port: port)]
    }

    public func pin(fingerprintHex: String, host: String, port: Int) {
        pins[Self.endpointKey(host: host, port: port)] = fingerprintHex.lowercased()
    }

    public func removePin(host: String, port: Int) {
        pins.removeValue(forKey: Self.endpointKey(host: host, port: port))
    }

    public func allPins() -> [String: String] {
        pins
    }
}

private final class SendableCompletionBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) {
        self.value = value
    }
}

/// `URLSessionDelegate` and `URLSessionTaskDelegate` enforcing `IPCamsCore.TLSPolicy`
/// and optional HTTP redirect suppression.
public final class TLSPolicySessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    public let policy: TLSPolicy
    public let disableRedirects: Bool
    public let untrustedCertificateHandler: UntrustedCertificateHandler?
    public let onCertificateObserved: (@Sendable (TLSCertificateInfo) -> Void)?

    public init(
        policy: TLSPolicy,
        disableRedirects: Bool = false,
        untrustedCertificateHandler: UntrustedCertificateHandler? = nil,
        onCertificateObserved: (@Sendable (TLSCertificateInfo) -> Void)? = nil
    ) {
        self.policy = policy
        self.disableRedirects = disableRedirects
        self.untrustedCertificateHandler = untrustedCertificateHandler
        self.onCertificateObserved = onCertificateObserved
        super.init()
    }

    /// Creates a configured `URLSession` bound to a `TLSPolicySessionDelegate`.
    public static func makeSession(
        policy: TLSPolicy,
        disableRedirects: Bool = false,
        timeoutIntervalForRequest: TimeInterval = 15,
        timeoutIntervalForResource: TimeInterval = 30,
        ephemeral: Bool = true,
        untrustedCertificateHandler: UntrustedCertificateHandler? = nil,
        onCertificateObserved: (@Sendable (TLSCertificateInfo) -> Void)? = nil
    ) -> URLSession {
        let config = ephemeral ? URLSessionConfiguration.ephemeral : URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeoutIntervalForRequest
        config.timeoutIntervalForResource = timeoutIntervalForResource
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil

        switch policy {
        case .modernStrict, .allowSelfSigned:
            config.tlsMinimumSupportedProtocolVersion = .TLSv12
        case .legacy:
            config.tlsMinimumSupportedProtocolVersion = .TLSv10
        }

        let delegate = TLSPolicySessionDelegate(
            policy: policy,
            disableRedirects: disableRedirects,
            untrustedCertificateHandler: untrustedCertificateHandler,
            onCertificateObserved: onCertificateObserved
        )
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    // MARK: - URLSessionDelegate

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host
        let port = challenge.protectionSpace.port
        let sslPolicy = SecPolicyCreateSSL(true, host as CFString)
        SecTrustSetPolicies(serverTrust, sslPolicy)

        var cfError: CFError?
        let isSystemTrusted = SecTrustEvaluateWithError(serverTrust, &cfError)
        let evaluationError = (cfError as Error?)?.localizedDescription

        let certInfo = Self.extractCertificateInfo(
            from: serverTrust,
            host: host,
            port: port,
            isSelfSigned: !isSystemTrusted,
            trustEvaluationError: evaluationError
        )
        if let certInfo {
            onCertificateObserved?(certInfo)
        }

        if isSystemTrusted {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }

        switch policy {
        case .modernStrict:
            completionHandler(.cancelAuthenticationChallenge, nil)

        case .allowSelfSigned, .legacy:
            if let handler = untrustedCertificateHandler, let certInfo {
                let trustBox = SendableCompletionBox(serverTrust)
                let completionBox = SendableCompletionBox(completionHandler)
                Task {
                    let decision = await handler(certInfo)
                    switch decision {
                    case .allow:
                        completionBox.value(.useCredential, URLCredential(trust: trustBox.value))
                    case .reject:
                        completionBox.value(.cancelAuthenticationChallenge, nil)
                    }
                }
            } else {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
            }
        }
    }

    // MARK: - URLSessionTaskDelegate

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if disableRedirects {
            completionHandler(nil)
        } else {
            completionHandler(request)
        }
    }

    // MARK: - Certificate Extraction

    public static func extractCertificateInfo(
        from trust: SecTrust,
        host: String,
        port: Int,
        isSelfSigned: Bool,
        trustEvaluationError: String? = nil
    ) -> TLSCertificateInfo? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }

        let derData = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: derData)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let colonFingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
        let subjectSummary = SecCertificateCopySubjectSummary(leaf) as String?

        return TLSCertificateInfo(
            host: host,
            port: port,
            sha256Fingerprint: colonFingerprint,
            sha256Hex: hex,
            subjectSummary: subjectSummary,
            isSelfSigned: isSelfSigned,
            trustEvaluationError: trustEvaluationError
        )
    }
}
