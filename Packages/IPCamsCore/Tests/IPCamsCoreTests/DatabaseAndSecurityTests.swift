import XCTest
@testable import IPCamsCore

final class DatabaseAndSecurityTests: XCTestCase {
    func testDatabasePersistenceEventQueriesAndNotifications() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("IPCamsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = IPCamsDatabase(directoryURL: tempDir)
        let stream = await db.changes()

        var iterator = stream.makeAsyncIterator()

        let cam1 = CameraConfig(name: "Front", homeEndpoint: NetworkEndpoint(host: "192.168.1.10", port: 554), tags: ["Outside"])
        let cam2 = CameraConfig(name: "Living", homeEndpoint: NetworkEndpoint(host: "192.168.1.11", port: 554), tags: ["Inside"])
        try await db.upsertCamera(cam1)
        try await db.upsertCamera(cam2)

        let firstChange = await iterator.next()
        XCTAssertEqual(firstChange, .camerasChanged)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_001_000)
        let t3 = Date(timeIntervalSince1970: 1_700_002_000)

        let ev1 = CameraEvent(cameraID: cam1.id, cameraName: cam1.name, kind: .motion, source: .local, timestamp: t1, isPinned: false)
        let ev2 = CameraEvent(cameraID: cam1.id, cameraName: cam1.name, kind: .person, source: .onvifProfileG, timestamp: t2, isPinned: true)
        let ev3 = CameraEvent(cameraID: cam2.id, cameraName: cam2.name, kind: .pet, source: .cloud, timestamp: t3, isPinned: false)

        try await db.addEvent(ev1)
        try await db.addEvent(ev2)
        try await db.addEvent(ev3)

        let pinnedEvents = try await db.queryEvents(EventQuery(pinnedOnly: true))
        XCTAssertEqual(pinnedEvents.map(\.id), [ev2.id])

        let cam1Events = try await db.queryEvents(EventQuery(cameraIDs: [cam1.id]))
        XCTAssertEqual(cam1Events.map(\.id), [ev2.id, ev1.id])

        let rangedEvents = try await db.queryEvents(EventQuery(kinds: [.motion, .pet], dateRange: t1...t2))
        XCTAssertEqual(rangedEvents.map(\.id), [ev1.id])

        let purged = try await db.purgeUnpinnedEvents(olderThan: t3)
        XCTAssertEqual(purged, 1)

        // Reload from disk via a fresh instance to verify atomic JSON persistence.
        let reloadedDB = IPCamsDatabase(directoryURL: tempDir)
        let reloadedCameras = try await reloadedDB.allCameras()
        XCTAssertEqual(reloadedCameras.count, 2)
        let remainingEvents = try await reloadedDB.queryEvents()
        XCTAssertEqual(remainingEvents.map(\.id), [ev3.id, ev2.id])
    }

    @MainActor
    func testAppLockManagerSaltedPINVerification() async throws {
        let store = InMemoryCredentialStore()
        let lockManager = AppLockManager(
            credentialStore: store,
            initiallyLocked: true,
            lockTimeoutSeconds: 10
        )

        try await lockManager.setPIN("2580")
        XCTAssertTrue(lockManager.hasPINConfigured)
        XCTAssertTrue(lockManager.isLocked)

        let storedRecord = try await store.loadString(forKey: AppLockManager.defaultPINKey)
        XCTAssertNotNil(storedRecord)
        XCTAssertFalse(storedRecord?.contains("2580") ?? true)

        let wrongAttempt = try await lockManager.verifyPIN("0000")
        XCTAssertFalse(wrongAttempt)
        XCTAssertTrue(lockManager.isLocked)
        XCTAssertEqual(lockManager.failedAttemptCount, 1)

        let rightAttempt = try await lockManager.verifyPIN("2580")
        XCTAssertTrue(rightAttempt)
        XCTAssertFalse(lockManager.isLocked)
        XCTAssertEqual(lockManager.failedAttemptCount, 0)

        let bgTime = Date(timeIntervalSince1970: 1_000)
        lockManager.recordBackgrounded(at: bgTime)
        lockManager.handleForegrounded(at: bgTime.addingTimeInterval(15), appLockEnabled: true)
        XCTAssertTrue(lockManager.isLocked)
    }
}
