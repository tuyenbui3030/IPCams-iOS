import Foundation
import IPCamsAnalytics
import IPCamsCore
import IPCamsMedia
import IPCamsNetwork
import Observation
#if canImport(NetworkExtension)
import NetworkExtension
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Top-level application tabs shared across iPhone `TabView` and iPad `NavigationSplitView`.
public enum AppTab: String, Hashable, CaseIterable, Identifiable {
    case live
    case cameras
    case events
    case settings

    public var id: String { rawValue }
}

/// Extra metadata from `App/Resources/vendors.json` beyond `CameraModelTemplate` fields.
public struct VendorTemplateExtra: Sendable, Equatable {
    public let fullID: String
    public let category: String?
    public let authMethod: AuthMethod
    public let defaultPorts: [String: Int]
    public let defaultChannel: String
    public let mjpegPath: String?
    public let notes: String?
}

@MainActor
private final class WeakContainerBox {
    weak var container: AppContainer?
}

/// Root dependency-injection and observable state container for IPCams.
@MainActor
@Observable
public final class AppContainer {
    // MARK: - Core Services (Locked Shared Interface)

    public let database: IPCamsDatabase
    public let credentialStore: KeychainCredentialStore
    public let vendorCatalog: VendorCatalog
    public let appLockManager: AppLockManager
    public let networkResolver: HomeAwayNetworkResolver
    public let sessionManager: CameraSessionManager
    public let alertDispatcher: AlertDispatcher
    public let quotaManager: StorageQuotaManager
    public let uploadManager: FanOutUploadManager
    public let recordingsDirectoryURL: URL

    public static let defaultTelegramBotTokenKey = "ipcams.telegram.botToken"

    // MARK: - Observable State (Locked Shared Interface)

    public var cameras: [CameraConfig] = []
    public var dashboards: [Dashboard] = []
    public var events: [CameraEvent] = []
    public var settings: AppSettings = .default
    public var selectedDashboardID: UUID?
    public var pendingPairingURI: PairingURI?
    public var pendingFocusCameraID: UUID?

    // MARK: - Additional App Navigation & UI State

    public var selectedTab: AppTab = .live
    public var pendingRTSPURL: URL?
    public var isPresentingAddCamera: Bool = false
    public var isPresentingLANTransfer: Bool = false
    public var presentTransferSheetForDemo: Bool = false
    public var vendorExtrasByCompositeKey: [String: VendorTemplateExtra]
    public var isLoaded: Bool = false
    public var lastErrorMessage: String?
    public var isLiveImmersiveMode: Bool = false

    public init(
        database: IPCamsDatabase? = nil,
        credentialStore: KeychainCredentialStore = KeychainCredentialStore(),
        vendorCatalog: VendorCatalog? = nil
    ) {
        let resolvedDatabase: IPCamsDatabase
        if let database {
            resolvedDatabase = database
        } else if let appSupportDB = try? IPCamsDatabase.applicationSupportDefault() {
            resolvedDatabase = appSupportDB
        } else {
            let fallbackDir = FileManager.default.temporaryDirectory.appendingPathComponent("IPCams", isDirectory: true)
            resolvedDatabase = IPCamsDatabase(directoryURL: fallbackDir)
        }

        let (loadedCatalog, loadedExtras) = Self.loadBundledVendorCatalog()

        let baseAppSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let recordingsRoot = baseAppSupport
            .appendingPathComponent("IPCams", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)

        self.database = resolvedDatabase
        self.credentialStore = credentialStore
        self.vendorCatalog = vendorCatalog ?? loadedCatalog
        self.vendorExtrasByCompositeKey = loadedExtras
        self.recordingsDirectoryURL = recordingsRoot
        self.appLockManager = AppLockManager(credentialStore: credentialStore)
        self.networkResolver = HomeAwayNetworkResolver(ssidProvider: Self.makeWiFiSSIDProvider())
        self.alertDispatcher = AlertDispatcher()
        self.quotaManager = StorageQuotaManager()
        self.uploadManager = FanOutUploadManager()

        let box = WeakContainerBox()
        let store = credentialStore
        self.sessionManager = CameraSessionManager(
            database: resolvedDatabase,
            networkResolver: self.networkResolver,
            alertDispatcher: self.alertDispatcher,
            quotaManager: self.quotaManager,
            uploadManager: self.uploadManager,
            appSettings: .default,
            passwordProvider: { camera in
                guard let key = camera.credentialKeychainID else { return nil }
                return try? await store.loadString(forKey: key)
            },
            onEventEmitted: { event in
                guard let container = box.container else { return }
                if let index = container.events.firstIndex(where: { $0.id == event.id }) {
                    container.events[index] = event
                } else {
                    container.events.insert(event, at: 0)
                }
            }
        )
        box.container = self
    }

    // MARK: - Data Lifecycle (Locked Shared Interface)

    public func reloadAll() async {
        do {
            try await database.load()
            let loadedCameras = try await database.allCameras()
            let loadedDashboards = try await database.allDashboards()
            let loadedEvents = try await database.queryEvents()
            let loadedSettings = try await database.loadSettings()

            self.cameras = loadedCameras
            self.dashboards = loadedDashboards
            self.events = loadedEvents
            self.settings = loadedSettings

            if let selected = selectedDashboardID,
               !loadedDashboards.contains(where: { $0.id == selected }) {
                self.selectedDashboardID = loadedDashboards.first?.id
            } else if selectedDashboardID == nil {
                self.selectedDashboardID = loadedDashboards.first?.id
            }

            try? await appLockManager.refreshConfiguration()
            appLockManager.handleForegrounded(appLockEnabled: loadedSettings.appLockEnabled)

            await networkResolver.startMonitoring()
            await applySettingsSideEffects(loadedSettings)
            await sessionManager.sync(cameras: loadedCameras, settings: loadedSettings)
            self.isLoaded = true
            self.lastErrorMessage = nil
        } catch {
            self.lastErrorMessage = error.localizedDescription
        }
    }

    /// Seeds deterministic in-memory demo cameras, dashboards, events, and selected tab
    /// when launched with `--demo-screenshot` for simulator UI capture.
    public func seedScreenshotDemoIfNeeded() async {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--demo-screenshot") else { return }

        settings.appLockEnabled = false
        settings.darkModeOnly = true

        if cameras.isEmpty {
            let frontPorch = CameraConfig(
                name: "Front Porch",
                vendorId: "Reolink",
                modelId: "RLC-810A",
                protocolMode: .rtspTCP,
                streamProfile: .main,
                authMethod: .digest,
                tlsPolicy: .modernStrict,
                homeEndpoint: NetworkEndpoint(host: "192.168.1.40", port: 554, path: "/h264Preview_01_main"),
                mainStreamPath: "/h264Preview_01_main",
                subStreamPath: "/h264Preview_01_sub",
                snapshotPath: "/cgi-bin/api.cgi?cmd=Snap",
                tags: ["Outdoor", "Front"],
                ptz: PTZSettings(
                    supported: true,
                    presets: [
                        PTZPreset(id: 1, name: "Doorstep"),
                        PTZPreset(id: 2, name: "Walkway")
                    ]
                ),
                motion: MotionSettings(enabled: true, sensitivity: 0.72, onCameraMotion: true),
                ai: AISettings(enabled: true, runOnlyOnMotion: true, detectPerson: true, detectVehicle: true),
                batteryPercent: nil
            )

            let driveway = CameraConfig(
                name: "Driveway 4K",
                vendorId: "Hikvision",
                modelId: "DS-2CD2",
                protocolMode: .rtspTCP,
                streamProfile: .main,
                authMethod: .digest,
                tlsPolicy: .modernStrict,
                homeEndpoint: NetworkEndpoint(host: "192.168.1.41", port: 554, path: "/Streaming/Channels/101"),
                mainStreamPath: "/Streaming/Channels/101",
                subStreamPath: "/Streaming/Channels/102",
                tags: ["Outdoor", "Front"],
                motion: MotionSettings(enabled: true, sensitivity: 0.65),
                ai: AISettings(enabled: true, runOnlyOnMotion: true, detectPerson: false, detectVehicle: true),
                recording: RecordingSettings(enabled: true, destinations: [.local, .cloud])
            )

            let backyard = CameraConfig(
                name: "Backyard Patio",
                vendorId: "Tapo",
                modelId: "C210",
                protocolMode: .rtspTCP,
                streamProfile: .main,
                authMethod: .basic,
                tlsPolicy: .modernStrict,
                homeEndpoint: NetworkEndpoint(host: "192.168.1.42", port: 554, path: "/stream1"),
                mainStreamPath: "/stream1",
                subStreamPath: "/stream2",
                tags: ["Outdoor"],
                ptz: PTZSettings(
                    supported: true,
                    presets: [
                        PTZPreset(id: 1, name: "Deck"),
                        PTZPreset(id: 2, name: "Garden")
                    ]
                ),
                batteryPercent: 86
            )

            let nursery = CameraConfig(
                name: "Nursery Cam",
                vendorId: "Axis",
                modelId: "VAPIX",
                protocolMode: .rtspTCP,
                streamProfile: .main,
                authMethod: .digest,
                tlsPolicy: .modernStrict,
                homeEndpoint: NetworkEndpoint(host: "192.168.1.43", port: 554, path: "/axis-media/media.amp"),
                mainStreamPath: "/axis-media/media.amp",
                tags: ["Indoor"],
                motion: MotionSettings(enabled: true, sensitivity: 0.8),
                ai: AISettings(enabled: true, runOnlyOnMotion: false, detectPerson: true, detectPet: true),
                audioEnabled: true,
                twoWayAudioEnabled: true
            )

            let livingRoom = CameraConfig(
                name: "Living Room",
                vendorId: "Amcrest",
                modelId: "IPC",
                protocolMode: .rtspTCP,
                streamProfile: .main,
                authMethod: .digest,
                tlsPolicy: .modernStrict,
                homeEndpoint: NetworkEndpoint(host: "192.168.1.44", port: 554, path: "/cam/realmonitor?channel=1&subtype=0"),
                mainStreamPath: "/cam/realmonitor?channel=1&subtype=0",
                subStreamPath: "/cam/realmonitor?channel=1&subtype=1",
                tags: ["Indoor"],
                motion: MotionSettings(enabled: true, sensitivity: 0.7),
                audioEnabled: true
            )

            let garageSide = CameraConfig(
                name: "Garage Side",
                vendorId: "Imou",
                modelId: "IPC",
                protocolMode: .rtspTCP,
                streamProfile: .main,
                authMethod: .digest,
                tlsPolicy: .modernStrict,
                homeEndpoint: NetworkEndpoint(host: "192.168.1.45", port: 554, path: "/cam/realmonitor?channel=1&subtype=0"),
                mainStreamPath: "/cam/realmonitor?channel=1&subtype=0",
                subStreamPath: "/cam/realmonitor?channel=1&subtype=1",
                tags: ["Outdoor"],
                motion: MotionSettings(enabled: true, sensitivity: 0.68),
                ai: AISettings(enabled: true, runOnlyOnMotion: true, detectPerson: true, detectVehicle: true)
            )

            self.cameras = [frontPorch, driveway, backyard, nursery, livingRoom, garageSide]
        }

        if dashboards.isEmpty, cameras.count >= 4 {
            let homeDashboard = Dashboard(
                name: "Home 2×2",
                layout: .grid2x2,
                cameraIDs: cameras.map(\.id)
            )
            let outdoorIDs = cameras.filter { $0.tags.contains("Outdoor") }.map(\.id)
            let outdoorDashboard = Dashboard(
                name: "Outdoor",
                tagFilter: "Outdoor",
                layout: .oneBigFourSmall,
                cameraIDs: outdoorIDs
            )
            self.dashboards = [homeDashboard, outdoorDashboard]
            self.selectedDashboardID = homeDashboard.id
        } else if let homeDashboard = dashboards.first(where: { $0.name == "Home 2×2" }) {
            self.selectedDashboardID = homeDashboard.id
        }

        if events.isEmpty, cameras.count >= 4 {
            let frontPorch = cameras[0]
            let driveway = cameras[1]
            let backyard = cameras[2]
            let nursery = cameras[3]
            let now = Date()

            self.events = [
                CameraEvent(
                    cameraID: frontPorch.id,
                    cameraName: frontPorch.name,
                    kind: .person,
                    source: .local,
                    timestamp: now.addingTimeInterval(-18 * 60),
                    durationSeconds: 14,
                    confidence: 0.94,
                    roiNormalized: NormalizedRect(x: 0.34, y: 0.28, width: 0.18, height: 0.48),
                    isPinned: true
                ),
                CameraEvent(
                    cameraID: driveway.id,
                    cameraName: driveway.name,
                    kind: .vehicle,
                    source: .onvifProfileG,
                    timestamp: now.addingTimeInterval(-75 * 60),
                    durationSeconds: 22,
                    confidence: 0.89,
                    roiNormalized: NormalizedRect(x: 0.12, y: 0.42, width: 0.36, height: 0.26),
                    isPinned: false
                ),
                CameraEvent(
                    cameraID: backyard.id,
                    cameraName: backyard.name,
                    kind: .pet,
                    source: .local,
                    timestamp: now.addingTimeInterval(-2.5 * 3600),
                    durationSeconds: 9,
                    confidence: 0.82,
                    roiNormalized: NormalizedRect(x: 0.52, y: 0.58, width: 0.14, height: 0.19),
                    isPinned: false
                ),
                CameraEvent(
                    cameraID: frontPorch.id,
                    cameraName: frontPorch.name,
                    kind: .doorbell,
                    source: .onvifProfileG,
                    timestamp: now.addingTimeInterval(-4.0 * 3600),
                    durationSeconds: 18,
                    confidence: 0.96,
                    roiNormalized: NormalizedRect(x: 0.40, y: 0.22, width: 0.22, height: 0.55),
                    isPinned: true
                ),
                CameraEvent(
                    cameraID: nursery.id,
                    cameraName: nursery.name,
                    kind: .sound,
                    source: .local,
                    timestamp: now.addingTimeInterval(-5.5 * 3600),
                    durationSeconds: 6,
                    confidence: 0.87,
                    roiNormalized: nil,
                    isPinned: false
                ),
                CameraEvent(
                    cameraID: driveway.id,
                    cameraName: driveway.name,
                    kind: .motion,
                    source: .onvifProfileG,
                    timestamp: now.addingTimeInterval(-7.5 * 3600),
                    durationSeconds: 11,
                    confidence: 0.78,
                    roiNormalized: NormalizedRect(x: 0.08, y: 0.35, width: 0.28, height: 0.30),
                    isPinned: false
                )
            ]
        }

        if let layoutIndex = args.firstIndex(of: "--screenshot-layout"),
           args.indices.contains(layoutIndex + 1),
           let parsedLayout = Self.parseGridLayoutAlias(args[layoutIndex + 1]) {
            if let selectedID = selectedDashboardID,
               let idx = dashboards.firstIndex(where: { $0.id == selectedID }) {
                dashboards[idx].layout = parsedLayout
            } else if !dashboards.isEmpty {
                dashboards[0].layout = parsedLayout
                selectedDashboardID = dashboards[0].id
            } else {
                let dash = Dashboard(name: "Live", layout: parsedLayout, cameraIDs: cameras.map(\.id))
                dashboards = [dash]
                selectedDashboardID = dash.id
            }
        }

        if args.contains("--screenshot-immersive") {
            isLiveImmersiveMode = true
        }

        if let modeIndex = args.firstIndex(of: "--screenshot-viewer-mode"),
           args.indices.contains(modeIndex + 1) {
            let rawMode = args[modeIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if ["compact16x9", "fillGrid", "fitGrid"].contains(rawMode) {
                UserDefaults.standard.set(rawMode, forKey: "ipcams.liveViewerMode")
            }
        }

        if let tabIndex = args.firstIndex(of: "--screenshot-tab"),
           args.indices.contains(tabIndex + 1) {
            switch args[tabIndex + 1].lowercased() {
            case "live":
                selectedTab = .live
                presentTransferSheetForDemo = false
            case "cameras":
                selectedTab = .cameras
                presentTransferSheetForDemo = false
            case "events":
                selectedTab = .events
                presentTransferSheetForDemo = false
            case "settings":
                selectedTab = .settings
                presentTransferSheetForDemo = false
            case "transfer":
                selectedTab = .cameras
                presentTransferSheetForDemo = true
            default:
                break
            }
        }
    }

    public func saveCamera(_ camera: CameraConfig, password: String?) async throws {
        var updated = camera
        updated.updatedAt = Date()

        let key = updated.credentialKeychainID ?? Self.credentialKey(for: updated.id)
        if let password {
            if password.isEmpty {
                try? await credentialStore.deleteSecret(forKey: key)
                updated.credentialKeychainID = nil
            } else {
                try await credentialStore.saveString(password, forKey: key)
                updated.credentialKeychainID = key
            }
        }

        try await database.upsertCamera(updated)
        if let index = cameras.firstIndex(where: { $0.id == updated.id }) {
            cameras[index] = updated
        } else {
            cameras.append(updated)
        }

        await sessionManager.sync(cameras: cameras, settings: settings)
    }

    public func deleteCamera(id: UUID) async throws {
        let existing = cameras.first { $0.id == id }
        await sessionManager.stopSession(for: id)

        if let key = existing?.credentialKeychainID {
            try? await credentialStore.deleteSecret(forKey: key)
        }

        try await database.deleteCamera(id: id)
        cameras.removeAll { $0.id == id }

        for idx in dashboards.indices {
            if dashboards[idx].cameraIDs.contains(id) {
                dashboards[idx].cameraIDs.removeAll { $0 == id }
                try? await database.upsertDashboard(dashboards[idx])
            }
        }
    }

    public func saveDashboard(_ dashboard: Dashboard) async throws {
        try await database.upsertDashboard(dashboard)
        if let index = dashboards.firstIndex(where: { $0.id == dashboard.id }) {
            dashboards[index] = dashboard
        } else {
            dashboards.append(dashboard)
        }
        if selectedDashboardID == nil {
            selectedDashboardID = dashboard.id
        }
    }

    public func deleteDashboard(id: UUID) async throws {
        try await database.deleteDashboard(id: id)
        dashboards.removeAll { $0.id == id }
        if selectedDashboardID == id {
            selectedDashboardID = dashboards.first?.id
        }
    }

    public func saveSettings(_ settings: AppSettings) async throws {
        try await database.updateSettings(settings)
        self.settings = settings
        await applySettingsSideEffects(settings)
        await sessionManager.updateAppSettings(settings)
    }

    public func pinEvent(id: UUID, pinned: Bool) async throws {
        try await database.setPinned(pinned, forEventID: id)
        if let index = events.firstIndex(where: { $0.id == id }) {
            events[index].isPinned = pinned
        }
    }

    public func deleteEvent(id: UUID) async throws {
        try await database.deleteEvent(id: id)
        events.removeAll { $0.id == id }
    }

    public func password(for camera: CameraConfig) async -> String? {
        guard let key = camera.credentialKeychainID else { return nil }
        return try? await credentialStore.loadString(forKey: key)
    }

    public func importBackup(
        cameras: [CameraConfig],
        dashboards: [Dashboard],
        settings: AppSettings?,
        replaceExisting: Bool
    ) async throws {
        let codec = IPCamsBackupCodec()
        let incomingSettings = settings ?? self.settings
        let document = IPCamsBackupDocument(
            cameras: cameras,
            dashboards: dashboards,
            settings: incomingSettings
        )

        let result = codec.applyImport(
            document,
            mode: replaceExisting ? .replace : .merge,
            existingCameras: self.cameras,
            existingDashboards: self.dashboards,
            existingSettings: self.settings
        )

        try await database.replaceAllCameras(result.cameras)
        try await database.replaceAllDashboards(result.dashboards)
        if settings != nil {
            try await database.updateSettings(result.settings)
            self.settings = result.settings
            await applySettingsSideEffects(result.settings)
        }

        self.cameras = result.cameras
        self.dashboards = result.dashboards

        if let selected = selectedDashboardID,
           !self.dashboards.contains(where: { $0.id == selected }) {
            self.selectedDashboardID = self.dashboards.first?.id
        } else if selectedDashboardID == nil {
            self.selectedDashboardID = self.dashboards.first?.id
        }

        await sessionManager.sync(cameras: self.cameras, settings: self.settings)
    }

    // MARK: - Deep Link Routing

    /// Handles `ipcams://live/camera?id=...`, `ipcams://live/layout?name=...`,
    /// `ipcams://pair?v=1&...`, and `rtsp://...` / `rtsps://...` URLs.
    public func handleOpenURL(_ url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "rtsp" || scheme == "rtsps" {
            pendingRTSPURL = url
            selectedTab = .cameras
            isPresentingAddCamera = true
            return
        }

        guard scheme == "ipcams" else { return }
        let host = url.host?.lowercased() ?? ""
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryMap = Dictionary(
            (components?.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let value = item.value else { return nil }
                return (item.name.lowercased(), value)
            },
            uniquingKeysWith: { _, latest in latest }
        )

        switch host {
        case "pair":
            if let pairingURI = try? PairingURI(uriString: url.absoluteString) {
                pendingPairingURI = pairingURI
            }

        case "live":
            selectedTab = .live
            let path = url.path.lowercased()
            if path.contains("camera"), let idStr = queryMap["id"], let camID = UUID(uuidString: idStr) {
                pendingFocusCameraID = camID
            } else if path.contains("layout"), let name = queryMap["name"] {
                applyDeepLinkLayout(named: name)
            }

        default:
            break
        }
    }

    private func applyDeepLinkLayout(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let matchedDashboard = dashboards.first(where: {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            selectedDashboardID = matchedDashboard.id
            return
        }

        if let parsedLayout = Self.parseGridLayoutAlias(trimmed) {
            if let activeID = selectedDashboardID,
               let index = dashboards.firstIndex(where: { $0.id == activeID }) {
                dashboards[index].layout = parsedLayout
                let updated = dashboards[index]
                Task { try? await saveDashboard(updated) }
            } else {
                let dashboard = Dashboard(
                    name: "Live (\(trimmed))",
                    layout: parsedLayout,
                    cameraIDs: cameras.map(\.id)
                )
                Task {
                    try? await saveDashboard(dashboard)
                    self.selectedDashboardID = dashboard.id
                }
            }
        }
    }

    public static func parseGridLayoutAlias(_ raw: String) -> IPCamsCore.GridLayout? {
        if let direct = IPCamsCore.GridLayout(rawValue: raw) {
            return direct
        }
        switch raw.lowercased() {
        case "1", "single": return .single
        case "2", "2v", "twovertical": return .twoVertical
        case "2h", "twohorizontal": return .twoHorizontal
        case "3", "three": return .three
        case "2x2", "grid2x2": return .grid2x2
        case "2x3", "grid2x3": return .grid2x3
        case "3x2", "grid3x2": return .grid3x2
        case "3x3", "grid3x3": return .grid3x3
        case "2x4", "grid2x4": return .grid2x4
        case "2x5", "grid2x5": return .grid2x5
        case "3x4", "grid3x4": return .grid3x4
        case "3x5", "grid3x5": return .grid3x5
        case "3x6", "grid3x6": return .grid3x6
        case "4x4", "grid4x4": return .grid4x4
        case "5x5", "grid5x5": return .grid5x5
        case "1b4s", "onebigfoursmall": return .oneBigFourSmall
        case "1b5s", "onebigfivesmall": return .oneBigFiveSmall
        case "1b12s", "onebigtwelvesmall": return .oneBigTwelveSmall
        case "2b8s", "twobigeightsmall": return .twoBigEightSmall
        case "3b4s", "threebigfoursmall": return .threeBigFourSmall
        default: return nil
        }
    }

    // MARK: - Private Side Effects & Bundled Resources

    private static func credentialKey(for cameraID: UUID) -> String {
        "ipcams.camera.\(cameraID.uuidString)"
    }

    private func applySettingsSideEffects(_ settings: AppSettings) async {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = settings.keepScreenAwake
        #endif

        var telegramToken: String?
        if let tokenKey = settings.telegramBotTokenKeychainID {
            telegramToken = try? await credentialStore.loadString(forKey: tokenKey)
        } else if let chatID = settings.telegramChatID, !chatID.isEmpty {
            telegramToken = try? await credentialStore.loadString(forKey: Self.defaultTelegramBotTokenKey)
        }

        let telegramConfig: TelegramAlertConfiguration?
        if let token = telegramToken, !token.isEmpty,
           let chatID = settings.telegramChatID, !chatID.isEmpty {
            telegramConfig = TelegramAlertConfiguration(botToken: token, chatID: chatID)
        } else {
            telegramConfig = nil
        }

        let webhookConfig: WebhookAlertConfiguration?
        if let webhookStr = settings.webhookURL,
           let webhookURL = URL(string: webhookStr),
           !webhookStr.isEmpty {
            webhookConfig = WebhookAlertConfiguration(url: webhookURL)
        } else {
            webhookConfig = nil
        }

        var alertConfig = await alertDispatcher.configuration
        alertConfig.telegram = telegramConfig
        alertConfig.webhook = webhookConfig
        await alertDispatcher.updateConfiguration(alertConfig)

        await uploadManager.setTransport(CloudDriveUploadTransport(), for: .cloud)
        await uploadManager.setTransport(
            WebhookTelegramUploadTransport(
                endpointURL: webhookConfig?.url,
                telegramBotToken: telegramToken,
                telegramChatID: settings.telegramChatID
            ),
            for: .telegramWebhook
        )
    }

    private static func makeWiFiSSIDProvider() -> WiFiSSIDProvider {
        {
            #if canImport(NetworkExtension)
            await withCheckedContinuation { continuation in
                NEHotspotNetwork.fetchCurrent { network in
                    continuation.resume(returning: network?.ssid)
                }
            }
            #else
            return nil
            #endif
        }
    }

    // MARK: - Bundled vendors.json Loading

    private struct FlatVendorJSONDocument: Decodable {
        let vendors: [FlatVendorEntry]
    }

    private struct FlatVendorEntry: Decodable {
        let id: String
        let vendor: String
        let model: String
        let category: String?
        let basedOn: String?
        let recommendedProtocol: String?
        let authType: String?
        let defaultPorts: [String: Int]?
        let defaultChannel: String?
        let mainStreamPath: String?
        let subStreamPath: String?
        let mjpegPath: String?
        let snapshotPath: String?
        let ptz: [String: String]?
        let notes: String?
    }

    private static func loadBundledVendorCatalog() -> (VendorCatalog, [String: VendorTemplateExtra]) {
        let candidateURL = Bundle.main.url(forResource: "vendors", withExtension: "json")
            ?? Bundle.main.url(forResource: "vendors", withExtension: "json", subdirectory: "Resources")

        guard let url = candidateURL,
              let data = try? Data(contentsOf: url) else {
            return (VendorCatalog(vendors: []), [:])
        }

        if let direct = try? VendorCatalog.load(from: data),
           direct.allVendors().contains(where: { !$0.models.isEmpty }) {
            return (direct, [:])
        }

        guard let flatDoc = try? JSONDecoder().decode(FlatVendorJSONDocument.self, from: data) else {
            return (VendorCatalog(vendors: []), [:])
        }

        var modelsByVendorID: [String: [CameraModelTemplate]] = [:]
        var displayNameByVendorID: [String: String] = [:]
        var orderedVendorIDs: [String] = []
        var extras: [String: VendorTemplateExtra] = [:]

        for entry in flatDoc.vendors {
            let parts = entry.id.split(separator: ":", maxSplits: 1).map(String.init)
            let vendorID = parts.first ?? entry.vendor
            let modelID = parts.count > 1 ? parts[1] : entry.id

            if displayNameByVendorID[vendorID] == nil {
                displayNameByVendorID[vendorID] = entry.vendor
                orderedVendorIDs.append(vendorID)
            }

            let proto = entry.recommendedProtocol.map(mapVendorProtocol)
            let ports = entry.defaultPorts ?? [:]
            let defaultPort = ports["rtsp"] ?? ports["http"] ?? ports["https"] ?? ports["onvif"]

            var ptzCommands = entry.ptz ?? [:]
            ptzCommands.removeValue(forKey: "type")

            let template = CameraModelTemplate(
                id: modelID,
                displayName: entry.model,
                basedOn: entry.basedOn,
                defaultPort: defaultPort,
                defaultProtocol: proto,
                snap: entry.snapshotPath,
                push: entry.mjpegPath,
                rtsp: entry.mainStreamPath,
                rtsp2: entry.subStreamPath,
                ptzCommands: ptzCommands
            )
            modelsByVendorID[vendorID, default: []].append(template)

            let compositeKey = "\(vendorID):\(modelID)"
            extras[compositeKey] = VendorTemplateExtra(
                fullID: entry.id,
                category: entry.category,
                authMethod: mapAuthMethod(entry.authType),
                defaultPorts: ports,
                defaultChannel: entry.defaultChannel ?? "1",
                mjpegPath: entry.mjpegPath,
                notes: entry.notes
            )
        }

        let definitions = orderedVendorIDs.map { vid in
            VendorDefinition(
                id: vid,
                displayName: displayNameByVendorID[vid] ?? vid,
                models: modelsByVendorID[vid] ?? []
            )
        }
        return (VendorCatalog(vendors: definitions), extras)
    }

    private static func mapVendorProtocol(_ raw: String) -> CameraProtocol {
        switch raw.lowercased() {
        case "rtsp_tcp", "rtsptcp": return .rtspTCP
        case "rtsp_udp", "rtspudp": return .rtspUDP
        case "rtsp_multicast", "rtspmulticast": return .rtspMulticast
        case "mjpeg", "mjpeg_push", "mjpegpush": return .mjpegPush
        case "snapshot", "snapshot_jpeg", "snapshotjpeg": return .snapshotJPEG
        case "http", "http_video", "httpvideo", "hls": return .httpVideo
        case "proprietary": return .proprietary
        case "p2p": return .p2p
        case "cloud": return .cloud
        default: return .auto
        }
    }

    private static func mapAuthMethod(_ raw: String?) -> AuthMethod {
        switch raw?.lowercased() {
        case "digest": return .digest
        case "basic": return .basic
        case "none": return .none
        default: return .auto
        }
    }
}
