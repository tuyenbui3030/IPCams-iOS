import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Observation)
import Observation
#endif
#if canImport(Security)
import Security
#endif

/// Biometric authentication modality available on the device.
public enum BiometricType: String, Sendable, Equatable {
    case none
    case touchID
    case faceID
    case opticID
}

/// Errors thrown by `AppLockManager`.
public enum AppLockError: Error, Sendable, Equatable {
    case emptyPIN
    case biometricsUnavailable
    case biometricEvaluationFailed(String)
    case randomGenerationFailed
}

/// Manages App Lock state, Face ID/Touch ID evaluation, and salted SHA-256 PIN verification.
#if canImport(Observation)
@Observable
@MainActor
public final class AppLockManager {
    private struct StoredPINRecord: Codable {
        let saltHex: String
        let digestHex: String
    }

    public static let defaultPINKey = "ipcams.applock.pin"

    public private(set) var isLocked: Bool
    public private(set) var hasPINConfigured: Bool
    public private(set) var failedAttemptCount: Int
    public var lockTimeoutSeconds: TimeInterval

    private let credentialStore: any CredentialStore
    private let pinCredentialKey: String
    private var lastBackgroundedAt: Date?

    public init(
        credentialStore: any CredentialStore = KeychainCredentialStore(),
        pinCredentialKey: String = AppLockManager.defaultPINKey,
        initiallyLocked: Bool = false,
        lockTimeoutSeconds: TimeInterval = 30
    ) {
        self.credentialStore = credentialStore
        self.pinCredentialKey = pinCredentialKey
        self.isLocked = initiallyLocked
        self.hasPINConfigured = false
        self.failedAttemptCount = 0
        self.lockTimeoutSeconds = max(0, lockTimeoutSeconds)
    }

    /// Loads whether a PIN is already stored in the credential store.
    public func refreshConfiguration() async throws {
        let data = try await credentialStore.loadSecret(forKey: pinCredentialKey)
        hasPINConfigured = data != nil
    }

    /// Stores a new PIN hashed with a fresh 16-byte cryptographic random salt using SHA-256.
    public func setPIN(_ pin: String) async throws {
        guard !pin.isEmpty else {
            throw AppLockError.emptyPIN
        }
        let salt = try generateRandomBytes(count: 16)
        let digest = Self.saltedSHA256(pin: pin, salt: salt)
        let record = StoredPINRecord(
            saltHex: Self.hexString(salt),
            digestHex: Self.hexString(digest)
        )
        let encoded = try JSONEncoder().encode(record)
        try await credentialStore.saveSecret(encoded, forKey: pinCredentialKey)
        hasPINConfigured = true
        failedAttemptCount = 0
    }

    /// Verifies the candidate PIN in constant time and unlocks on match.
    public func verifyPIN(_ pin: String) async throws -> Bool {
        guard let encoded = try await credentialStore.loadSecret(forKey: pinCredentialKey),
              let record = try? JSONDecoder().decode(StoredPINRecord.self, from: encoded),
              let salt = Self.data(fromHex: record.saltHex),
              let expectedDigest = Self.data(fromHex: record.digestHex) else {
            failedAttemptCount += 1
            return false
        }

        let candidateDigest = Self.saltedSHA256(pin: pin, salt: salt)
        let matches = Self.constantTimeEquals(candidateDigest, expectedDigest)
        if matches {
            isLocked = false
            failedAttemptCount = 0
            return true
        } else {
            failedAttemptCount += 1
            return false
        }
    }

    /// Removes the configured PIN from the credential store.
    public func clearPIN() async throws {
        try await credentialStore.deleteSecret(forKey: pinCredentialKey)
        hasPINConfigured = false
        failedAttemptCount = 0
    }

    /// Immediately locks the application.
    public func lock() {
        isLocked = true
    }

    /// Records when the app entered the background for timeout-based auto-locking.
    public func recordBackgrounded(at date: Date = Date()) {
        lastBackgroundedAt = date
    }

    /// Evaluates whether the app should lock upon returning to foreground.
    public func handleForegrounded(at date: Date = Date(), appLockEnabled: Bool) {
        guard appLockEnabled else {
            isLocked = false
            lastBackgroundedAt = nil
            return
        }
        if let backgroundedAt = lastBackgroundedAt {
            if date.timeIntervalSince(backgroundedAt) >= lockTimeoutSeconds {
                isLocked = true
            }
            lastBackgroundedAt = nil
        } else if hasPINConfigured {
            isLocked = true
        }
    }

    /// Returns the device's supported biometric authentication type.
    public func biometricAvailability() -> BiometricType {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return .none
        }
        switch context.biometryType {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        case .none: return .none
        @unknown default: return .none
        }
        #else
        return .none
        #endif
    }

    /// Prompts the user for Face ID / Touch ID authentication and unlocks if successful.
    public func unlockWithBiometrics(reason: String = "Unlock IPCams") async throws -> Bool {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) else {
            throw AppLockError.biometricsUnavailable
        }

        do {
            let success = try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: reason
            )
            if success {
                isLocked = false
                failedAttemptCount = 0
            }
            return success
        } catch {
            throw AppLockError.biometricEvaluationFailed(error.localizedDescription)
        }
        #else
        throw AppLockError.biometricsUnavailable
        #endif
    }

    // MARK: - Hashing & Helpers

    private func generateRandomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        #if canImport(Security)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw AppLockError.randomGenerationFailed
        }
        #else
        var rng = SystemRandomNumberGenerator()
        for index in 0..<count {
            bytes[index] = UInt8.random(in: 0...UInt8.max, using: &rng)
        }
        #endif
        return Data(bytes)
    }

    static func saltedSHA256(pin: String, salt: Data) -> Data {
        var payload = Data()
        payload.reserveCapacity(salt.count + pin.utf8.count)
        payload.append(salt)
        payload.append(Data(pin.utf8))
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: payload))
        #else
        return pureSwiftSHA256(payload)
        #endif
    }

    private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func data(fromHex hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let nextIndex = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index = nextIndex
        }
        return bytes
    }

    #if !canImport(CryptoKit)
    private static func pureSwiftSHA256(_ data: Data) -> Data {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
        ]
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]

        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while (message.count % 64) != 56 {
            message.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> shift) & 0xff))
        }

        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let offset = chunkStart + i * 4
                w[i] = (UInt32(message[offset]) << 24)
                    | (UInt32(message[offset + 1]) << 16)
                    | (UInt32(message[offset + 2]) << 8)
                    | UInt32(message[offset + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }
            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
            h[5] = h[5] &+ f
            h[6] = h[6] &+ g
            h[7] = h[7] &+ hh
        }

        var output = Data(capacity: 32)
        for word in h {
            output.append(UInt8((word >> 24) & 0xff))
            output.append(UInt8((word >> 16) & 0xff))
            output.append(UInt8((word >> 8) & 0xff))
            output.append(UInt8(word & 0xff))
        }
        return output
    }
    #endif
}
#else
@MainActor
public final class AppLockManager {
    public private(set) var isLocked: Bool = false
    public private(set) var hasPINConfigured: Bool = false
    public private(set) var failedAttemptCount: Int = 0
    public var lockTimeoutSeconds: TimeInterval = 30
    public init() {}
}
#endif
