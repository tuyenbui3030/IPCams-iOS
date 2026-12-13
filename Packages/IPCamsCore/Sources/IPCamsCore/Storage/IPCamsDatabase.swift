import Foundation

/// Filter criteria for querying stored camera events.
public struct EventQuery: Sendable, Equatable {
    public var kinds: Set<EventKind>?
    public var cameraIDs: Set<UUID>?
    public var sources: Set<EventSource>?
    public var dateRange: ClosedRange<Date>?
    public var pinnedOnly: Bool
    public var limit: Int?

    public init(
        kinds: Set<EventKind>? = nil,
        cameraIDs: Set<UUID>? = nil,
        sources: Set<EventSource>? = nil,
        dateRange: ClosedRange<Date>? = nil,
        pinnedOnly: Bool = false,
        limit: Int? = nil
    ) {
        self.kinds = kinds
        self.cameraIDs = cameraIDs
        self.sources = sources
        self.dateRange = dateRange
        self.pinnedOnly = pinnedOnly
        self.limit = limit
    }
}

/// Change notification emitted by `IPCamsDatabase` when persisted state mutates.
public enum DatabaseChange: Sendable, Equatable {
    case camerasChanged
    case dashboardsChanged
    case eventsChanged
    case settingsChanged
    case reloaded
}

/// Errors thrown by `IPCamsDatabase`.
public enum IPCamsDatabaseError: Error, Sendable, Equatable {
    case applicationSupportDirectoryUnavailable
    case persistenceFailed(String)
}

/// Actor-based durable JSON file store using atomic writes in the Application Support directory.
public actor IPCamsDatabase {
    private struct Snapshot: Codable, Sendable {
        var schemaVersion: Int
        var cameras: [CameraConfig]
        var dashboards: [Dashboard]
        var events: [CameraEvent]
        var settings: AppSettings

        static let currentSchemaVersion = 1

        init(
            schemaVersion: Int = Snapshot.currentSchemaVersion,
            cameras: [CameraConfig] = [],
            dashboards: [Dashboard] = [],
            events: [CameraEvent] = [],
            settings: AppSettings = .default
        ) {
            self.schemaVersion = schemaVersion
            self.cameras = cameras
            self.dashboards = dashboards
            self.events = events
            self.settings = settings
        }
    }

    public let fileURL: URL

    private var snapshot: Snapshot
    private var isLoaded: Bool = false
    private var observers: [UUID: AsyncStream<DatabaseChange>.Continuation] = [:]

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(fileURL: URL) {
        self.fileURL = fileURL
        self.snapshot = Snapshot()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    /// Creates a database backed by `database.json` inside `directoryURL`.
    public init(directoryURL: URL, filename: String = "database.json") {
        self.init(fileURL: directoryURL.appendingPathComponent(filename, isDirectory: false))
    }

    /// Creates a database stored in `<Application Support>/IPCams/database.json`.
    public static func applicationSupportDefault(
        fileManager: FileManager = .default
    ) throws -> IPCamsDatabase {
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw IPCamsDatabaseError.applicationSupportDirectoryUnavailable
        }
        let folder = appSupport.appendingPathComponent("IPCams", isDirectory: true)
        return IPCamsDatabase(directoryURL: folder)
    }

    // MARK: - Observation

    /// Subscribes to database mutation events.
    public func changes() -> AsyncStream<DatabaseChange> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<DatabaseChange>.makeStream()
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id: id) }
        }
        return stream
    }

    // MARK: - Lifecycle

    /// Explicitly loads persisted state from disk (called lazily by queries/mutations if needed).
    public func load() throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            snapshot = try decoder.decode(Snapshot.self, from: data)
        } else {
            snapshot = Snapshot()
        }
        isLoaded = true
        notify(.reloaded)
    }

    // MARK: - Cameras

    public func allCameras() throws -> [CameraConfig] {
        try ensureLoaded()
        return snapshot.cameras
    }

    public func camera(id: UUID) throws -> CameraConfig? {
        try ensureLoaded()
        return snapshot.cameras.first { $0.id == id }
    }

    public func cameras(withTag tag: String) throws -> [CameraConfig] {
        try ensureLoaded()
        return snapshot.cameras.filter { $0.tags.contains(tag) }
    }

    public func upsertCamera(_ camera: CameraConfig) throws {
        try ensureLoaded()
        if let index = snapshot.cameras.firstIndex(where: { $0.id == camera.id }) {
            snapshot.cameras[index] = camera
        } else {
            snapshot.cameras.append(camera)
        }
        try persist()
        notify(.camerasChanged)
    }

    public func replaceAllCameras(_ cameras: [CameraConfig]) throws {
        try ensureLoaded()
        snapshot.cameras = cameras
        try persist()
        notify(.camerasChanged)
    }

    public func deleteCamera(id: UUID) throws {
        try ensureLoaded()
        snapshot.cameras.removeAll { $0.id == id }
        try persist()
        notify(.camerasChanged)
    }

    // MARK: - Dashboards

    public func allDashboards() throws -> [Dashboard] {
        try ensureLoaded()
        return snapshot.dashboards
    }

    public func dashboard(id: UUID) throws -> Dashboard? {
        try ensureLoaded()
        return snapshot.dashboards.first { $0.id == id }
    }

    public func upsertDashboard(_ dashboard: Dashboard) throws {
        try ensureLoaded()
        if let index = snapshot.dashboards.firstIndex(where: { $0.id == dashboard.id }) {
            snapshot.dashboards[index] = dashboard
        } else {
            snapshot.dashboards.append(dashboard)
        }
        try persist()
        notify(.dashboardsChanged)
    }

    public func replaceAllDashboards(_ dashboards: [Dashboard]) throws {
        try ensureLoaded()
        snapshot.dashboards = dashboards
        try persist()
        notify(.dashboardsChanged)
    }

    public func deleteDashboard(id: UUID) throws {
        try ensureLoaded()
        snapshot.dashboards.removeAll { $0.id == id }
        try persist()
        notify(.dashboardsChanged)
    }

    // MARK: - Events

    public func addEvent(_ event: CameraEvent) throws {
        try ensureLoaded()
        if let index = snapshot.events.firstIndex(where: { $0.id == event.id }) {
            snapshot.events[index] = event
        } else {
            snapshot.events.append(event)
        }
        try persist()
        notify(.eventsChanged)
    }

    public func deleteEvent(id: UUID) throws {
        try ensureLoaded()
        snapshot.events.removeAll { $0.id == id }
        try persist()
        notify(.eventsChanged)
    }

    public func setPinned(_ isPinned: Bool, forEventID id: UUID) throws {
        try ensureLoaded()
        if let index = snapshot.events.firstIndex(where: { $0.id == id }) {
            snapshot.events[index].isPinned = isPinned
            try persist()
            notify(.eventsChanged)
        }
    }

    /// Removes unpinned events older than `cutoffDate` (preserving pinned events).
    @discardableResult
    public func purgeUnpinnedEvents(olderThan cutoffDate: Date) throws -> Int {
        try ensureLoaded()
        let before = snapshot.events.count
        snapshot.events.removeAll { !$0.isPinned && $0.timestamp < cutoffDate }
        let removed = before - snapshot.events.count
        if removed > 0 {
            try persist()
            notify(.eventsChanged)
        }
        return removed
    }

    /// Queries stored events sorted newest-first using the supplied filters.
    public func queryEvents(_ query: EventQuery = EventQuery()) throws -> [CameraEvent] {
        try ensureLoaded()
        let filtered = snapshot.events.filter { event in
            if query.pinnedOnly && !event.isPinned {
                return false
            }
            if let kinds = query.kinds, !kinds.contains(event.kind) {
                return false
            }
            if let cameraIDs = query.cameraIDs, !cameraIDs.contains(event.cameraID) {
                return false
            }
            if let sources = query.sources, !sources.contains(event.source) {
                return false
            }
            if let dateRange = query.dateRange, !dateRange.contains(event.timestamp) {
                return false
            }
            return true
        }
        .sorted { $0.timestamp > $1.timestamp }

        if let limit = query.limit, limit >= 0 {
            return Array(filtered.prefix(limit))
        }
        return filtered
    }

    // MARK: - Settings

    public func loadSettings() throws -> AppSettings {
        try ensureLoaded()
        return snapshot.settings
    }

    public func updateSettings(_ settings: AppSettings) throws {
        try ensureLoaded()
        snapshot.settings = settings
        try persist()
        notify(.settingsChanged)
    }

    // MARK: - Private Helpers

    private func ensureLoaded() throws {
        guard !isLoaded else { return }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            snapshot = try decoder.decode(Snapshot.self, from: data)
        }
        isLoaded = true
    }

    private func persist() throws {
        let directory = fileURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        do {
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            throw IPCamsDatabaseError.persistenceFailed(error.localizedDescription)
        }
    }

    private func notify(_ change: DatabaseChange) {
        for continuation in observers.values {
            continuation.yield(change)
        }
    }

    private func removeObserver(id: UUID) {
        observers.removeValue(forKey: id)
    }
}
