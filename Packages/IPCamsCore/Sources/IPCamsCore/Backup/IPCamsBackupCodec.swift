import Foundation

/// Errors thrown while encoding, decoding, or validating `.ipcams` backup documents.
public enum IPCamsBackupError: Error, Sendable, Equatable {
    case unsupportedSchemaVersion(Int)
}

/// Strategy for importing a `.ipcams` backup into existing application state.
public enum BackupImportMode: String, Codable, Sendable, Equatable {
    case replace
    case merge
}

/// Serializable `.ipcams` JSON document format for exporting and importing configuration.
public struct IPCamsBackupDocument: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var exportedAt: Date
    public var includesCredentials: Bool
    public var cameras: [CameraConfig]
    public var dashboards: [Dashboard]
    public var settings: AppSettings
    /// Optional map of credential keychain ID -> secret value, populated only when `includesCredentials == true`.
    public var credentials: [String: String]?

    public init(
        schemaVersion: Int = IPCamsBackupDocument.currentSchemaVersion,
        exportedAt: Date = Date(),
        includesCredentials: Bool = false,
        cameras: [CameraConfig] = [],
        dashboards: [Dashboard] = [],
        settings: AppSettings = .default,
        credentials: [String: String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.includesCredentials = includesCredentials
        self.cameras = cameras
        self.dashboards = dashboards
        self.settings = settings
        self.credentials = includesCredentials ? credentials : nil
    }
}

/// Outcome of merging or replacing local configuration with an imported `.ipcams` document.
public struct BackupImportResult: Sendable, Equatable {
    public var cameras: [CameraConfig]
    public var dashboards: [Dashboard]
    public var settings: AppSettings
    public var credentialsToImport: [String: String]
    public var addedCameraCount: Int
    public var updatedCameraCount: Int
    public var addedDashboardCount: Int
    public var updatedDashboardCount: Int

    public init(
        cameras: [CameraConfig],
        dashboards: [Dashboard],
        settings: AppSettings,
        credentialsToImport: [String: String],
        addedCameraCount: Int,
        updatedCameraCount: Int,
        addedDashboardCount: Int,
        updatedDashboardCount: Int
    ) {
        self.cameras = cameras
        self.dashboards = dashboards
        self.settings = settings
        self.credentialsToImport = credentialsToImport
        self.addedCameraCount = addedCameraCount
        self.updatedCameraCount = updatedCameraCount
        self.addedDashboardCount = addedDashboardCount
        self.updatedDashboardCount = updatedDashboardCount
    }
}

/// Encodes, decodes, redacts, and imports `.ipcams` backup archives.
public struct IPCamsBackupCodec: Sendable {
    public init() {}

    /// Builds an `IPCamsBackupDocument`, stripping secrets whenever `includeCredentials` is `false`.
    public func makeDocument(
        cameras: [CameraConfig],
        dashboards: [Dashboard],
        settings: AppSettings,
        credentials: [String: String] = [:],
        includeCredentials: Bool = false,
        redactCredentialReferences: Bool = false,
        exportedAt: Date = Date()
    ) -> IPCamsBackupDocument {
        let sanitizedCameras: [CameraConfig]
        let sanitizedSettings: AppSettings

        if !includeCredentials && redactCredentialReferences {
            sanitizedCameras = cameras.map { camera in
                var copy = camera
                copy.credentialKeychainID = nil
                return copy
            }
            var settingsCopy = settings
            settingsCopy.telegramBotTokenKeychainID = nil
            sanitizedSettings = settingsCopy
        } else {
            sanitizedCameras = cameras
            sanitizedSettings = settings
        }

        let exportedCredentials: [String: String]? = includeCredentials ? credentials : nil
        return IPCamsBackupDocument(
            schemaVersion: IPCamsBackupDocument.currentSchemaVersion,
            exportedAt: exportedAt,
            includesCredentials: includeCredentials,
            cameras: sanitizedCameras,
            dashboards: dashboards,
            settings: sanitizedSettings,
            credentials: exportedCredentials
        )
    }

    /// Encodes a backup document into `.ipcams` JSON data.
    public func encode(_ document: IPCamsBackupDocument) throws -> Data {
        var normalized = document
        if !normalized.includesCredentials {
            normalized.credentials = nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(normalized)
    }

    /// Decodes `.ipcams` JSON data and validates schema version compatibility.
    public func decode(_ data: Data) throws -> IPCamsBackupDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(IPCamsBackupDocument.self, from: data)
        guard document.schemaVersion >= 1 && document.schemaVersion <= IPCamsBackupDocument.currentSchemaVersion else {
            throw IPCamsBackupError.unsupportedSchemaVersion(document.schemaVersion)
        }
        return document
    }

    /// Applies an imported backup document using `replace` or `merge` semantics.
    public func applyImport(
        _ document: IPCamsBackupDocument,
        mode: BackupImportMode,
        existingCameras: [CameraConfig],
        existingDashboards: [Dashboard],
        existingSettings: AppSettings
    ) -> BackupImportResult {
        let credentialsToImport = document.includesCredentials ? (document.credentials ?? [:]) : [:]

        switch mode {
        case .replace:
            return BackupImportResult(
                cameras: document.cameras,
                dashboards: document.dashboards,
                settings: document.settings,
                credentialsToImport: credentialsToImport,
                addedCameraCount: document.cameras.count,
                updatedCameraCount: 0,
                addedDashboardCount: document.dashboards.count,
                updatedDashboardCount: 0
            )

        case .merge:
            var mergedCameras = existingCameras
            var addedCameras = 0
            var updatedCameras = 0

            for incoming in document.cameras {
                if let index = mergedCameras.firstIndex(where: { $0.id == incoming.id }) {
                    mergedCameras[index] = incoming
                    updatedCameras += 1
                } else {
                    mergedCameras.append(incoming)
                    addedCameras += 1
                }
            }

            var mergedDashboards = existingDashboards
            var addedDashboards = 0
            var updatedDashboards = 0

            for incoming in document.dashboards {
                if let index = mergedDashboards.firstIndex(where: { $0.id == incoming.id }) {
                    mergedDashboards[index] = incoming
                    updatedDashboards += 1
                } else {
                    mergedDashboards.append(incoming)
                    addedDashboards += 1
                }
            }

            return BackupImportResult(
                cameras: mergedCameras,
                dashboards: mergedDashboards,
                settings: document.settings,
                credentialsToImport: credentialsToImport,
                addedCameraCount: addedCameras,
                updatedCameraCount: updatedCameras,
                addedDashboardCount: addedDashboards,
                updatedDashboardCount: updatedDashboards
            )
        }
    }

    /// Imports a `.ipcams` document directly into `IPCamsDatabase` and an optional `CredentialStore`.
    @discardableResult
    public func importDocument(
        _ document: IPCamsBackupDocument,
        mode: BackupImportMode,
        into database: IPCamsDatabase,
        credentialStore: (any CredentialStore)? = nil
    ) async throws -> BackupImportResult {
        let existingCameras = try await database.allCameras()
        let existingDashboards = try await database.allDashboards()
        let existingSettings = try await database.loadSettings()

        let result = applyImport(
            document,
            mode: mode,
            existingCameras: existingCameras,
            existingDashboards: existingDashboards,
            existingSettings: existingSettings
        )

        try await database.replaceAllCameras(result.cameras)
        try await database.replaceAllDashboards(result.dashboards)
        try await database.updateSettings(result.settings)

        if let credentialStore {
            for (key, secret) in result.credentialsToImport {
                try await credentialStore.saveString(secret, forKey: key)
            }
        }
        return result
    }
}
