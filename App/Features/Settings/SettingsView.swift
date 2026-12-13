import IPCamsAnalytics
import IPCamsCore
import IPCamsMedia
import IPCamsNetwork
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum SettingsConstants {
    static let defaultTelegramTokenKey = "ipcams.telegram.botToken"
    static let ipcamsUTType = UTType(filenameExtension: "ipcams", conformingTo: .json) ?? .json
}

private struct IPCamsBackupFileDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [SettingsConstants.ipcamsUTType, .json]
    }

    var data: Data

    init(data: Data = Data()) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let fileData = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = fileData
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

public struct SettingsView: View {
    private let container: AppContainer

    // Security / PIN state
    @State private var showingPINSheet: Bool = false

    // Storage Quota state
    @State private var diskUsageBytes: Int64 = 0
    @State private var pinnedDiskBytes: Int64 = 0
    @State private var recordedClipCount: Int = 0
    @State private var isCleaningQuota: Bool = false
    @State private var quotaFeedback: String?

    // Upload & Alert Destinations state
    @State private var telegramBotToken: String = ""
    @State private var telegramChatID: String = ""
    @State private var webhookURLText: String = ""
    @State private var alertTestFeedback: String?
    @State private var isTestingAlerts: Bool = false

    // Backup & Sync state
    @State private var includeCredentialsInExport: Bool = false
    @State private var isExportingBackup: Bool = false
    @State private var isImportingBackup: Bool = false
    @State private var exportDocument: IPCamsBackupFileDocument = IPCamsBackupFileDocument()
    @State private var pendingImportDocument: IPCamsBackupDocument?
    @State private var showingImportModeDialog: Bool = false
    @State private var backupFeedback: String?
    @State private var showingLANQRTransfer: Bool = false

    // Network & Diagnostics state
    @State private var newSSIDInput: String = ""
    @State private var currentNetworkState: NetworkPathState?
    @State private var showingDiagnosticsSheet: Bool = false

    @State private var errorMessage: String?

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        NavigationStack {
            Form {
                videoAndPerformanceSection
                securityAndPrivacySection
                storageQuotasSection
                uploadAndAlertsSection
                backupAndSyncSection
                networkAndDiagnosticsSection
            }
            .navigationTitle("Settings")
            .task {
                await loadInitialState()
            }
            .sheet(isPresented: $showingPINSheet) {
                NavigationStack {
                    PINConfigurationSheet(appLockManager: container.appLockManager)
                }
            }
            .sheet(isPresented: $showingLANQRTransfer) {
                LANQRTransferView(container: container)
            }
            .sheet(isPresented: $showingDiagnosticsSheet) {
                NavigationStack {
                    StreamDiagnosticsSheet(container: container)
                }
            }
            .fileExporter(
                isPresented: $isExportingBackup,
                document: exportDocument,
                contentType: .json,
                defaultFilename: "IPCams-Backup.ipcams"
            ) { result in
                switch result {
                case .success(let url):
                    backupFeedback = "Exported backup to \(url.lastPathComponent)."
                case .failure(let error):
                    errorMessage = "Export failed: \(error.localizedDescription)"
                }
            }
            .fileImporter(
                isPresented: $isImportingBackup,
                allowedContentTypes: [SettingsConstants.ipcamsUTType, .json, .data],
                allowsMultipleSelection: false
            ) { result in
                handleFileImportResult(result)
            }
            .confirmationDialog(
                "Import .ipcams Backup",
                isPresented: $showingImportModeDialog,
                titleVisibility: .visible
            ) {
                Button("Merge with Existing") {
                    applyPendingImport(replaceExisting: false)
                }
                Button("Replace All Existing", role: .destructive) {
                    applyPendingImport(replaceExisting: true)
                }
                Button("Cancel", role: .cancel) {
                    pendingImportDocument = nil
                }
            } message: {
                if let doc = pendingImportDocument {
                    Text("Found \(doc.cameras.count) camera(s) and \(doc.dashboards.count) dashboard(s). Choose how to import.")
                }
            }
            .alert("Settings Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    // MARK: - Sections

    private var videoAndPerformanceSection: some View {
        Section {
            Picker("Default Decoder Tier", selection: settingsBinding(\.defaultDecoderPreference)) {
                Text("Auto (3-Tier)").tag(DecoderPreference.autoThreeTier)
                Text("Direct Surface (GPU)").tag(DecoderPreference.directSurfaceOnly)
                Text("VideoToolbox (HW)").tag(DecoderPreference.videoToolboxBitmap)
                Text("Software Fallback").tag(DecoderPreference.softwareFallback)
            }

            Toggle(isOn: settingsBinding(\.powerSafeMode)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Power-Safe Mode")
                    Text("Decode I-frames only to reduce battery & thermal load")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("Keep Screen Awake", isOn: Binding(
                get: { container.settings.keepScreenAwake },
                set: { newValue in
                    UIApplication.shared.isIdleTimerDisabled = newValue
                    updateSettings { $0.keepScreenAwake = newValue }
                }
            ))

            Toggle("Dim Screen on Idle", isOn: settingsBinding(\.dimScreenOnIdle))
            Toggle("Background Audio", isOn: settingsBinding(\.backgroundAudioEnabled))
            Toggle("Dark Mode Only", isOn: settingsBinding(\.darkModeOnly))
        } header: {
            Label("Video & Performance", systemImage: "cpu")
        }
    }

    private var securityAndPrivacySection: some View {
        Section {
            Toggle("App Lock", isOn: Binding(
                get: { container.settings.appLockEnabled },
                set: { newValue in
                    updateSettings { $0.appLockEnabled = newValue }
                    if newValue && !container.appLockManager.hasPINConfigured {
                        showingPINSheet = true
                    }
                }
            ))

            let biometricType = container.appLockManager.biometricAvailability()
            Toggle(biometricLabel(for: biometricType), isOn: settingsBinding(\.biometricEnabled))
                .disabled(biometricType == .none || !container.settings.appLockEnabled)

            Button {
                showingPINSheet = true
            } label: {
                HStack {
                    Text(container.appLockManager.hasPINConfigured ? "Change PIN" : "Set PIN")
                    Spacer()
                    Text(container.appLockManager.hasPINConfigured ? "Configured" : "Not Set")
                        .font(.caption)
                        .foregroundStyle(container.appLockManager.hasPINConfigured ? .green : .secondary)
                }
            }
        } header: {
            Label("Security & Privacy", systemImage: "lock.shield")
        }
    }

    private var storageQuotasSection: some View {
        Section {
            quotaRow(title: "Local Quota", keyPath: \.localQuotaMB)
            quotaRow(title: "Cloud Quota", keyPath: \.cloudQuotaMB)
            quotaRow(title: "FTP Quota", keyPath: \.ftpQuotaMB)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Local Disk Usage")
                    Spacer()
                    Text("\(formattedBytes(diskUsageBytes)) (\(recordedClipCount) clips)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if pinnedDiskBytes > 0 {
                    HStack {
                        Text("Protected (Pinned)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(formattedBytes(pinnedDiskBytes))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                }
            }

            Button {
                Task {
                    await runQuotaCleanup()
                }
            } label: {
                HStack {
                    Label("Run Quota Cleanup", systemImage: "trash.slash")
                    Spacer()
                    if isCleaningQuota {
                        ProgressView()
                    }
                }
            }
            .disabled(isCleaningQuota)

            if let quotaFeedback {
                Text(quotaFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Label("Recording & Storage Quotas", systemImage: "internaldrive")
        }
    }

    private var uploadAndAlertsSection: some View {
        Section {
            SecureField("Telegram Bot Token", text: $telegramBotToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("Telegram Chat ID", text: $telegramChatID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("HTTP(S) Webhook URL", text: $webhookURLText)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Button("Save Alert Destinations") {
                Task {
                    await saveAlertDestinations()
                }
            }

            HStack(spacing: 12) {
                Button {
                    Task {
                        await testLocalNotification()
                    }
                } label: {
                    Label("Test Notification", systemImage: "bell.badge")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    Task {
                        await testWebhookAndTelegram()
                    }
                } label: {
                    Label("Test Webhook", systemImage: "paperplane")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(isTestingAlerts)

            if let alertTestFeedback {
                Text(alertTestFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Label("Upload & Alert Destinations", systemImage: "bell.and.waves.left.and.right")
        }
    }

    private var backupAndSyncSection: some View {
        Section {
            Toggle("Include Credentials in Export", isOn: $includeCredentialsInExport)

            Button {
                Task {
                    await prepareExportDocument()
                }
            } label: {
                Label("Export .ipcams Backup", systemImage: "square.and.arrow.up")
            }

            Button {
                isImportingBackup = true
            } label: {
                Label("Import .ipcams Backup", systemImage: "square.and.arrow.down")
            }

            Button {
                showingLANQRTransfer = true
            } label: {
                Label("LAN QR Transfer", systemImage: "qrcode")
            }

            if let backupFeedback {
                Text(backupFeedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Label("Backup & Sync (.ipcams)", systemImage: "arrow.triangle.2.circlepath")
        }
    }

    private var networkAndDiagnosticsSection: some View {
        Section {
            ForEach(container.settings.homeWiFiSSIDs, id: \.self) { ssid in
                HStack {
                    Image(systemName: "wifi")
                        .foregroundStyle(.blue)
                    Text(ssid)
                    Spacer()
                    if currentNetworkState?.currentSSID == ssid {
                        Text("Active")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.2))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                }
            }
            .onDelete { offsets in
                updateSettings { settings in
                    settings.homeWiFiSSIDs.remove(atOffsets: offsets)
                }
            }

            HStack {
                TextField("Add Home Wi-Fi SSID", text: $newSSIDInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") {
                    addHomeSSID(newSSIDInput)
                }
                .disabled(newSSIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Button {
                Task {
                    let state = await container.networkResolver.snapshotState()
                    currentNetworkState = state
                    if let ssid = state.currentSSID, !ssid.isEmpty {
                        addHomeSSID(ssid)
                    } else {
                        errorMessage = "No active Wi-Fi SSID detected. Enter the SSID manually."
                    }
                }
            } label: {
                Label("Add Current Wi-Fi SSID", systemImage: "wifi.circle")
            }

            Button {
                showingDiagnosticsSheet = true
            } label: {
                HStack {
                    Label("Stream & Network Diagnostics", systemImage: "waveform.path.ecg")
                    Spacer()
                    Text("\(container.sessionManager.liveCameraCount) active")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Label("Network & Diagnostics", systemImage: "network")
        }
    }

    // MARK: - Helpers

    private func quotaRow(title: String, keyPath: WritableKeyPath<AppSettings, Int>) -> some View {
        Stepper(
            value: Binding(
                get: { container.settings[keyPath: keyPath] },
                set: { newValue in
                    updateSettings { $0[keyPath: keyPath] = max(0, newValue) }
                }
            ),
            in: 0 ... 1_048_576,
            step: 512
        ) {
            HStack {
                Text(title)
                Spacer()
                Text("\(container.settings[keyPath: keyPath]) MB")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func settingsBinding<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { container.settings[keyPath: keyPath] },
            set: { newValue in
                updateSettings { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    private func updateSettings(_ transform: (inout AppSettings) -> Void) {
        var updated = container.settings
        transform(&updated)
        container.settings = updated
        Task {
            do {
                try await container.saveSettings(updated)
            } catch {
                errorMessage = "Failed to save settings: \(error.localizedDescription)"
            }
        }
    }

    private func loadInitialState() async {
        try? await container.appLockManager.refreshConfiguration()
        UIApplication.shared.isIdleTimerDisabled = container.settings.keepScreenAwake

        let key = container.settings.telegramBotTokenKeychainID ?? SettingsConstants.defaultTelegramTokenKey
        telegramBotToken = (try? await container.credentialStore.loadString(forKey: key)) ?? ""
        telegramChatID = container.settings.telegramChatID ?? ""
        webhookURLText = container.settings.webhookURL ?? ""

        currentNetworkState = await container.networkResolver.snapshotState()
        await refreshDiskUsage()
    }

    private static func recordingsRootURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("IPCams", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    private static func recordingsDirectories() -> [URL] {
        let root = recordingsRootURL()
        var dirs: [URL] = [root]
        if let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in children {
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    dirs.append(url)
                }
            }
        }
        return dirs
    }

    private func pinnedRecordingPaths() -> Set<String> {
        let root = Self.recordingsRootURL()
        var paths = Set<String>()
        for event in container.events where event.isPinned {
            if let videoPath = event.videoPath, !videoPath.isEmpty {
                paths.insert(videoPath)
                paths.insert(root.appendingPathComponent(videoPath).path)
                paths.insert(
                    root
                        .appendingPathComponent(event.cameraID.uuidString, isDirectory: true)
                        .appendingPathComponent(videoPath)
                        .path
                )
            }
        }
        return paths
    }

    private func refreshDiskUsage() async {
        do {
            let pinned = pinnedRecordingPaths()
            let normalizedPinned = Set(pinned.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
            var totalBytes: Int64 = 0
            var totalPinned: Int64 = 0
            var totalCount = 0

            for dir in Self.recordingsDirectories() {
                let items = try await container.quotaManager.listRecordings(
                    in: dir,
                    pinnedStandardizedPaths: normalizedPinned,
                    allowedExtensions: ["mp4", "mov"]
                )
                totalBytes += items.reduce(0) { $0 + $1.byteSize }
                totalPinned += items.filter(\.isPinned).reduce(0) { $0 + $1.byteSize }
                totalCount += items.count
            }

            diskUsageBytes = totalBytes
            pinnedDiskBytes = totalPinned
            recordedClipCount = totalCount
        } catch {
            diskUsageBytes = 0
            pinnedDiskBytes = 0
            recordedClipCount = 0
        }
    }

    private func runQuotaCleanup() async {
        isCleaningQuota = true
        defer { isCleaningQuota = false }
        do {
            let pinned = pinnedRecordingPaths()
            let dirs = Self.recordingsDirectories()
            let totalQuotaBytes = Int64(max(0, container.settings.localQuotaMB)) * 1_048_576
            let normalizedPinned = Set(pinned.map { URL(fileURLWithPath: $0).standardizedFileURL.path })

            var bytesByDir: [(url: URL, bytes: Int64)] = []
            var grandTotalBytes: Int64 = 0
            for dir in dirs {
                let items = try await container.quotaManager.listRecordings(
                    in: dir,
                    pinnedStandardizedPaths: normalizedPinned,
                    allowedExtensions: ["mp4", "mov"]
                )
                let dirBytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
                bytesByDir.append((dir, dirBytes))
                grandTotalBytes += dirBytes
            }

            var deletedCount = 0
            var reclaimedBytes: Int64 = 0
            if grandTotalBytes > totalQuotaBytes {
                var remainingGlobalBudgetBytes = totalQuotaBytes
                // Allocate budget proportional / sequentially and enforce via StorageQuotaManager
                for entry in bytesByDir {
                    let otherBytes = max(0, grandTotalBytes - entry.bytes)
                    let allowedForDirBytes = max(0, remainingGlobalBudgetBytes - otherBytes)
                    let allowedForDirMB = Int(allowedForDirBytes / 1_048_576)
                    let result = try await container.quotaManager.enforceQuota(
                        in: entry.url,
                        quotaMB: allowedForDirMB,
                        pinnedPaths: pinned,
                        allowedExtensions: ["mp4", "mov"]
                    )
                    deletedCount += result.deletedURLs.count
                    reclaimedBytes += result.reclaimedBytes
                    grandTotalBytes -= result.reclaimedBytes
                    remainingGlobalBudgetBytes = max(0, totalQuotaBytes)
                }
            }

            await refreshDiskUsage()
            quotaFeedback = "Cleanup complete: removed \(deletedCount) clip(s), reclaimed \(formattedBytes(reclaimedBytes))."
        } catch {
            errorMessage = "Quota cleanup failed: \(error.localizedDescription)"
        }
    }

    private func saveAlertDestinations() async {
        let trimmedToken = telegramBotToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedChat = telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWebhook = webhookURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenKey = container.settings.telegramBotTokenKeychainID ?? SettingsConstants.defaultTelegramTokenKey

        do {
            if trimmedToken.isEmpty {
                try await container.credentialStore.deleteSecret(forKey: tokenKey)
            } else {
                try await container.credentialStore.saveString(trimmedToken, forKey: tokenKey)
            }

            var updated = container.settings
            updated.telegramBotTokenKeychainID = trimmedToken.isEmpty ? nil : tokenKey
            updated.telegramChatID = trimmedChat.isEmpty ? nil : trimmedChat
            updated.webhookURL = trimmedWebhook.isEmpty ? nil : trimmedWebhook
            container.settings = updated
            try await container.saveSettings(updated)

            await syncAlertDispatcherConfiguration(
                token: trimmedToken,
                chatID: trimmedChat,
                webhookString: trimmedWebhook
            )
            alertTestFeedback = "Alert destinations saved."
        } catch {
            errorMessage = "Failed to save alert destinations: \(error.localizedDescription)"
        }
    }

    private func syncAlertDispatcherConfiguration(
        token: String,
        chatID: String,
        webhookString: String
    ) async {
        let tgConfig: TelegramAlertConfiguration? = (!token.isEmpty && !chatID.isEmpty)
            ? TelegramAlertConfiguration(botToken: token, chatID: chatID)
            : nil
        let webhookConfig: WebhookAlertConfiguration? = URL(string: webhookString)
            .flatMap { $0.scheme != nil ? WebhookAlertConfiguration(url: $0) : nil }

        var config = await container.alertDispatcher.configuration
        config.telegram = tgConfig
        config.webhook = webhookConfig
        await container.alertDispatcher.updateConfiguration(config)
    }

    private func testLocalNotification() async {
        isTestingAlerts = true
        defer { isTestingAlerts = false }

        do {
            let authorized = try await container.alertDispatcher.requestNotificationAuthorization()
            guard authorized else {
                alertTestFeedback = "Notification permission denied in iOS Settings."
                return
            }

            let testCamID = container.cameras.first?.id ?? UUID()
            await container.alertDispatcher.resetCooldowns(for: testCamID)
            var config = await container.alertDispatcher.configuration
            config.localNotificationsEnabled = true
            await container.alertDispatcher.updateConfiguration(config)

            let testEvent = CameraEvent(
                cameraID: testCamID,
                cameraName: container.cameras.first?.name ?? "IPCams Test",
                kind: .motion,
                source: .local,
                confidence: 0.99
            )
            let report = await container.alertDispatcher.dispatch(event: testEvent)
            alertTestFeedback = "Notification: \(describeChannelStatus(report.localNotification))"
        } catch {
            alertTestFeedback = "Notification test failed: \(error.localizedDescription)"
        }
    }

    private func testWebhookAndTelegram() async {
        isTestingAlerts = true
        defer { isTestingAlerts = false }

        let trimmedToken = telegramBotToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedChat = telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWebhook = webhookURLText.trimmingCharacters(in: .whitespacesAndNewlines)

        await syncAlertDispatcherConfiguration(
            token: trimmedToken,
            chatID: trimmedChat,
            webhookString: trimmedWebhook
        )

        let testCamID = container.cameras.first?.id ?? UUID()
        let testEvent = CameraEvent(
            cameraID: testCamID,
            cameraName: container.cameras.first?.name ?? "IPCams Test",
            kind: .motion,
            source: .local,
            confidence: 0.95
        )
        let report = await container.alertDispatcher.dispatch(event: testEvent)
        alertTestFeedback = "Webhook: \(describeChannelStatus(report.webhook)) • Telegram: \(describeChannelStatus(report.telegram))"
    }

    private func prepareExportDocument() async {
        do {
            var credentials: [String: String] = [:]
            if includeCredentialsInExport {
                for camera in container.cameras {
                    if let key = camera.credentialKeychainID,
                       let secret = try? await container.credentialStore.loadString(forKey: key) {
                        credentials[key] = secret
                    }
                }
                if let tgKey = container.settings.telegramBotTokenKeychainID,
                   let token = try? await container.credentialStore.loadString(forKey: tgKey) {
                    credentials[tgKey] = token
                }
            }

            let codec = IPCamsBackupCodec()
            let doc = codec.makeDocument(
                cameras: container.cameras,
                dashboards: container.dashboards,
                settings: container.settings,
                credentials: credentials,
                includeCredentials: includeCredentialsInExport,
                redactCredentialReferences: !includeCredentialsInExport
            )
            let encoded = try codec.encode(doc)
            exportDocument = IPCamsBackupFileDocument(data: encoded)
            isExportingBackup = true
        } catch {
            errorMessage = "Unable to prepare backup export: \(error.localizedDescription)"
        }
    }

    private func handleFileImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = "File selection failed: \(error.localizedDescription)"

        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let data = try Data(contentsOf: url)
                let doc = try IPCamsBackupCodec().decode(data)
                pendingImportDocument = doc
                showingImportModeDialog = true
            } catch {
                errorMessage = "Invalid .ipcams backup file: \(error.localizedDescription)"
            }
        }
    }

    private func applyPendingImport(replaceExisting: Bool) {
        guard let doc = pendingImportDocument else { return }
        pendingImportDocument = nil

        Task {
            do {
                if doc.includesCredentials, let creds = doc.credentials {
                    for (key, secret) in creds {
                        try await container.credentialStore.saveString(secret, forKey: key)
                    }
                }
                try await container.importBackup(
                    cameras: doc.cameras,
                    dashboards: doc.dashboards,
                    settings: doc.settings,
                    replaceExisting: replaceExisting
                )
                await loadInitialState()
                backupFeedback = "Imported \(doc.cameras.count) camera(s) and \(doc.dashboards.count) dashboard(s)."
            } catch {
                errorMessage = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    private func addHomeSSID(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !container.settings.homeWiFiSSIDs.contains(trimmed) {
            updateSettings { $0.homeWiFiSSIDs.append(trimmed) }
        }
        newSSIDInput = ""
    }

    private func biometricLabel(for type: BiometricType) -> String {
        switch type {
        case .faceID: return "Unlock with Face ID"
        case .touchID: return "Unlock with Touch ID"
        case .opticID: return "Unlock with Optic ID"
        case .none: return "Biometrics Unavailable"
        }
    }

    private func describeChannelStatus(_ status: AlertChannelStatus) -> String {
        switch status {
        case .delivered: return "Delivered"
        case .skippedDisabled: return "Disabled"
        case .skippedCooldown: return "Cooldown"
        case .skippedNotConfigured: return "Not Configured"
        case let .failed(reason): return "Failed (\(reason))"
        }
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - PIN Configuration Sheet

private struct PINConfigurationSheet: View {
    let appLockManager: AppLockManager

    @Environment(\.dismiss) private var dismiss

    @State private var currentPIN: String = ""
    @State private var newPIN: String = ""
    @State private var confirmPIN: String = ""
    @State private var errorText: String?

    var body: some View {
        Form {
            if appLockManager.hasPINConfigured {
                Section("Current PIN") {
                    SecureField("Enter current PIN", text: $currentPIN)
                        .keyboardType(.numberPad)
                }
            }

            Section("New PIN") {
                SecureField("New PIN (4+ digits)", text: $newPIN)
                    .keyboardType(.numberPad)
                SecureField("Confirm New PIN", text: $confirmPIN)
                    .keyboardType(.numberPad)
            }

            if let errorText {
                Section {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button("Save PIN") {
                    Task {
                        await savePIN()
                    }
                }
                .disabled(newPIN.count < 4 || newPIN != confirmPIN)

                if appLockManager.hasPINConfigured {
                    Button("Remove PIN", role: .destructive) {
                        Task {
                            await removePIN()
                        }
                    }
                }
            }
        }
        .navigationTitle(appLockManager.hasPINConfigured ? "Change PIN" : "Set PIN")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    dismiss()
                }
            }
        }
    }

    private func savePIN() async {
        do {
            if appLockManager.hasPINConfigured {
                let valid = try await appLockManager.verifyPIN(currentPIN)
                guard valid else {
                    errorText = "Current PIN is incorrect."
                    return
                }
            }
            try await appLockManager.setPIN(newPIN)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func removePIN() async {
        do {
            let valid = try await appLockManager.verifyPIN(currentPIN)
            guard valid else {
                errorText = "Enter your current PIN to remove it."
                return
            }
            try await appLockManager.clearPIN()
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - Stream & Network Diagnostics Sheet

private struct StreamDiagnosticsSheet: View {
    let container: AppContainer

    @Environment(\.dismiss) private var dismiss
    @State private var pathState: NetworkPathState?

    var body: some View {
        let controllers = container.sessionManager.controllers
        let activeCount = container.sessionManager.liveCameraCount
        let totalFPS = controllers.values.reduce(0.0) { $0 + $1.metrics.fpsRendered }
        let totalBitrate = controllers.values.reduce(0.0) { $0 + $1.metrics.bitrateKbps }

        List {
            Section("Local Network Status") {
                if let pathState {
                    LabeledContent("Connectivity", value: pathState.isSatisfied ? "Connected" : "Offline")
                    LabeledContent("Interface", value: interfaceSummary(pathState))
                    LabeledContent("Wi-Fi SSID", value: pathState.currentSSID ?? "Unavailable")
                    if pathState.isExpensive {
                        LabeledContent("Path", value: "Expensive / Metered")
                    }
                    if pathState.isConstrained {
                        LabeledContent("Low Data Mode", value: "Enabled")
                    }
                } else {
                    ProgressView("Inspecting network path…")
                }
            }

            Section("Active Streams Summary") {
                LabeledContent("Active Streams", value: "\(activeCount)")
                LabeledContent("Aggregate Rendered FPS", value: String(format: "%.1f fps", totalFPS))
                LabeledContent("Aggregate Bitrate", value: String(format: "%.0f kbps", totalBitrate))
                LabeledContent("Configured Decoder Policy", value: decoderPreferenceLabel(container.settings.defaultDecoderPreference))
            }

            Section("Per-Camera Stream Telemetry") {
                if controllers.isEmpty {
                    Text("No active or initialized camera sessions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let sortedControllers = controllers.values.sorted {
                        $0.config.name < $1.config.name
                    }
                    ForEach(sortedControllers, id: \.config.id) { controller in
                        let metrics = controller.metrics
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Circle()
                                    .fill(metrics.isFresh ? Color.green : Color.red)
                                    .frame(width: 8, height: 8)
                                Text(controller.config.name)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(connectionStateLabel(controller.connectionState))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 12) {
                                Text(String(format: "FPS: %.1f / %.1f", metrics.fpsRendered, metrics.fpsReceived))
                                Text(String(format: "%.0f kbps", metrics.bitrateKbps))
                                Text("Drop: \(metrics.droppedFrames)")
                            }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                            HStack {
                                Text("Decoder: \(decoderTierLabel(metrics.activeDecoderTier))")
                                Spacer()
                                if let route = controller.resolvedRoute {
                                    Text("Route: \(route == .home ? "Home LAN" : "Remote")")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") {
                    dismiss()
                }
            }
        }
        .task {
            pathState = await container.networkResolver.snapshotState()
            for await update in await container.networkResolver.pathUpdates() {
                pathState = update
            }
        }
    }

    private func interfaceSummary(_ state: NetworkPathState) -> String {
        var interfaces: [String] = []
        if state.isWiFi { interfaces.append("Wi-Fi") }
        if state.isWiredEthernet { interfaces.append("Ethernet") }
        if state.isCellular { interfaces.append("Cellular") }
        return interfaces.isEmpty ? "None" : interfaces.joined(separator: " + ")
    }

    private func decoderPreferenceLabel(_ pref: DecoderPreference) -> String {
        switch pref {
        case .autoThreeTier: return "Auto (3-Tier)"
        case .directSurfaceOnly: return "Direct Surface"
        case .videoToolboxBitmap: return "VideoToolbox"
        case .softwareFallback: return "Software"
        }
    }

    private func decoderTierLabel(_ tier: DecoderTier) -> String {
        switch tier {
        case .directSurface: return "Direct Surface (Tier 1)"
        case .videoToolboxPixelBuffer: return "VideoToolbox (Tier 2)"
        case .mjpegSoftware: return "MJPEG SW (Tier 3)"
        case .avPlayerHLS: return "AVPlayer HLS (Tier 3)"
        case .softwareBridge: return "Software Bridge (Tier 3)"
        }
    }

    private func connectionStateLabel(_ state: ConnectionState) -> String {
        switch state {
        case .idle: return "Idle"
        case .connecting: return "Connecting"
        case .live: return "Live"
        case let .reconnecting(attempt): return "Reconnecting (#\(attempt))"
        case let .failed(reason): return "Failed: \(reason)"
        }
    }
}
