import Foundation

/// Strategy for selecting among the 3-tier video decoding pipelines.
public enum DecoderPreference: String, Codable, Sendable, CaseIterable, Hashable {
    case autoThreeTier
    case directSurfaceOnly
    case videoToolboxBitmap
    case softwareFallback
}

/// Global application preferences persisted locally.
public struct AppSettings: Codable, Sendable, Equatable {
    /// When enabled, only I-frames are decoded to conserve battery and CPU.
    public var powerSafeMode: Bool
    public var dimScreenOnIdle: Bool
    public var keepScreenAwake: Bool
    public var darkModeOnly: Bool
    public var appLockEnabled: Bool
    public var biometricEnabled: Bool
    public var localQuotaMB: Int
    public var cloudQuotaMB: Int
    public var ftpQuotaMB: Int
    public var telegramBotTokenKeychainID: String?
    public var telegramChatID: String?
    public var webhookURL: String?
    public var backgroundAudioEnabled: Bool
    public var defaultDecoderPreference: DecoderPreference
    public var homeWiFiSSIDs: [String]

    public static let `default` = AppSettings()

    public init(
        powerSafeMode: Bool = false,
        dimScreenOnIdle: Bool = true,
        keepScreenAwake: Bool = true,
        darkModeOnly: Bool = true,
        appLockEnabled: Bool = false,
        biometricEnabled: Bool = false,
        localQuotaMB: Int = 4096,
        cloudQuotaMB: Int = 2048,
        ftpQuotaMB: Int = 2048,
        telegramBotTokenKeychainID: String? = nil,
        telegramChatID: String? = nil,
        webhookURL: String? = nil,
        backgroundAudioEnabled: Bool = false,
        defaultDecoderPreference: DecoderPreference = .autoThreeTier,
        homeWiFiSSIDs: [String] = []
    ) {
        self.powerSafeMode = powerSafeMode
        self.dimScreenOnIdle = dimScreenOnIdle
        self.keepScreenAwake = keepScreenAwake
        self.darkModeOnly = darkModeOnly
        self.appLockEnabled = appLockEnabled
        self.biometricEnabled = biometricEnabled
        self.localQuotaMB = max(0, localQuotaMB)
        self.cloudQuotaMB = max(0, cloudQuotaMB)
        self.ftpQuotaMB = max(0, ftpQuotaMB)
        self.telegramBotTokenKeychainID = telegramBotTokenKeychainID
        self.telegramChatID = telegramChatID
        self.webhookURL = webhookURL
        self.backgroundAudioEnabled = backgroundAudioEnabled
        self.defaultDecoderPreference = defaultDecoderPreference
        self.homeWiFiSSIDs = homeWiFiSSIDs
    }
}
