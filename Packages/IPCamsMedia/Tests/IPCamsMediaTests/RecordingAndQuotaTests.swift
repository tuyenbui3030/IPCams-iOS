import Foundation
import IPCamsCore
import XCTest
@testable import IPCamsMedia

final class RecordingAndQuotaTests: XCTestCase {
    func testPreRecordingBufferIDRAlignedFlushAndTrimming() {
        let buffer = PreRecordingBuffer(maxDurationSeconds: 2.0)

        // Leading delta frames before first IDR are ignored
        buffer.append(EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.1, isKeyFrame: false, data: Data([0x41])))
        XCTAssertEqual(buffer.count, 0)

        // GOP 1: t = 1.0 ... 1.5
        buffer.append(EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 1.0, isKeyFrame: true, data: Data([0x65, 0x01])))
        buffer.append(EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 1.5, isKeyFrame: false, data: Data([0x41, 0x01])))

        // GOP 2: t = 2.0 ... 2.5
        buffer.append(EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 2.0, isKeyFrame: true, data: Data([0x65, 0x02])))
        buffer.append(EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 2.5, isKeyFrame: false, data: Data([0x41, 0x02])))

        // GOP 3: t = 4.5 (span from GOP 2 = 2.5s >= 2.0s, so GOP 1 trims away cleanly on IDR boundary!)
        buffer.append(EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 4.5, isKeyFrame: true, data: Data([0x65, 0x03])))

        let drained = buffer.drainIDRAligned(clear: false)
        XCTAssertFalse(drained.isEmpty)
        XCTAssertTrue(drained.first?.isKeyFrame == true)
        XCTAssertEqual(drained.first?.pts, 2.0)
        XCTAssertEqual(drained.map(\.pts), [2.0, 2.5, 4.5])
    }

    func testStorageQuotaManagerProtectsPinnedClipsAndEvictsFIFO() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("IPCamsQuotaTest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let oldPinned = tempDir.appendingPathComponent("01-old-pinned.mp4")
        let oldUnpinned = tempDir.appendingPathComponent("02-old-unpinned.mp4")
        let newUnpinned = tempDir.appendingPathComponent("03-new-unpinned.mp4")

        let chunk = Data(repeating: 0x7F, count: 600_000) // ~0.57 MB each (~1.71 MB total)
        try chunk.write(to: oldPinned)
        try chunk.write(to: oldUnpinned)
        try chunk.write(to: newUnpinned)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.creationDate: base, .modificationDate: base], ofItemAtPath: oldPinned.path)
        try fm.setAttributes([.creationDate: base.addingTimeInterval(10), .modificationDate: base.addingTimeInterval(10)], ofItemAtPath: oldUnpinned.path)
        try fm.setAttributes([.creationDate: base.addingTimeInterval(20), .modificationDate: base.addingTimeInterval(20)], ofItemAtPath: newUnpinned.path)

        let manager = StorageQuotaManager()
        // Quota 1 MB: total is ~1.71 MB, so 1 unpinned file (~0.57 MB) must be evicted -> ~1.14 MB? Still > 1 MB,
        // wait: 1 MB = 1_048_576 bytes, 2 * 600_000 = 1_200_000 > 1_048_576! Let's make chunk 500_000 so 2 files = 1_000_000 <= 1 MB.
        let halfMB = Data(repeating: 0x5A, count: 500_000)
        try halfMB.write(to: oldPinned)
        try halfMB.write(to: oldUnpinned)
        try halfMB.write(to: newUnpinned)
        try fm.setAttributes([.creationDate: base, .modificationDate: base], ofItemAtPath: oldPinned.path)
        try fm.setAttributes([.creationDate: base.addingTimeInterval(10), .modificationDate: base.addingTimeInterval(10)], ofItemAtPath: oldUnpinned.path)
        try fm.setAttributes([.creationDate: base.addingTimeInterval(20), .modificationDate: base.addingTimeInterval(20)], ofItemAtPath: newUnpinned.path)

        let result = try await manager.enforceQuota(
            in: tempDir,
            quotaMB: 1,
            pinnedPaths: [oldPinned.path],
            allowedExtensions: ["mp4"]
        )

        XCTAssertEqual(result.deletedURLs.map(\.lastPathComponent), ["02-old-unpinned.mp4"])
        XCTAssertTrue(fm.fileExists(atPath: oldPinned.path), "Pinned file must never be deleted")
        XCTAssertFalse(fm.fileExists(atPath: oldUnpinned.path), "Oldest unpinned file must be evicted")
        XCTAssertTrue(fm.fileExists(atPath: newUnpinned.path), "Newer unpinned file remains within quota")
    }

    func testG711ULawAndALawDecodeAndEncodeSanity() {
        // u-Law silence (0xFF and 0x7F -> 0)
        XCTAssertEqual(G711Codec.decodeULaw(0xFF), 0)
        XCTAssertEqual(G711Codec.decodeULaw(0x7F), 0)

        // u-Law positive/negative max magnitude (0x80 -> +32124, 0x00 -> -32124)
        XCTAssertEqual(G711Codec.decodeULaw(0x80), 32124)
        XCTAssertEqual(G711Codec.decodeULaw(0x00), -32124)

        // Round-trip encode/decode u-Law within quantization tolerance
        let original: Int16 = 12_000
        let encodedU = G711Codec.encodeULaw(original)
        let decodedU = G711Codec.decodeULaw(encodedU)
        XCTAssertLessThan(abs(Int(decodedU) - Int(original)), 512)

        // a-Law silence (0xD5 -> +8, 0x55 -> -8)
        XCTAssertEqual(G711Codec.decodeALaw(0xD5), 8)
        XCTAssertEqual(G711Codec.decodeALaw(0x55), -8)

        let encodedA = G711Codec.encodeALaw(-10_000)
        let decodedA = G711Codec.decodeALaw(encodedA)
        XCTAssertLessThan(abs(Int(decodedA) - (-10_000)), 512)

        let floatSamples = G711Codec.decodeULawToFloat(Data([0xFF, 0x80, 0x00]))
        XCTAssertEqual(floatSamples.count, 3)
        XCTAssertEqual(floatSamples[0], 0, accuracy: 0.0001)
        XCTAssertGreaterThan(floatSamples[1], 0.95)
        XCTAssertLessThan(floatSamples[2], -0.95)
    }

    func testFanOutUploadManagerAtomicRefCountDeletesTempFileOnlyWhenAllChannelsFinish() async throws {
        struct MockTransport: UploadChannelTransport {
            let delayNanoseconds: UInt64
            let shouldFail: Bool
            func upload(job: FanOutUploadJob, channel: UploadChannel) async throws {
                try await Task.sleep(nanoseconds: delayNanoseconds)
                if shouldFail {
                    throw NSError(domain: "MockUpload", code: 500)
                }
            }
        }

        let fm = FileManager.default
        let tempFile = fm.temporaryDirectory.appendingPathComponent("staged-\(UUID().uuidString).mp4")
        try Data("video-bytes".utf8).write(to: tempFile)
        XCTAssertTrue(fm.fileExists(atPath: tempFile.path))

        let manager = FanOutUploadManager(
            cloudTransport: MockTransport(delayNanoseconds: 20_000_000, shouldFail: false),
            ftpTransport: MockTransport(delayNanoseconds: 40_000_000, shouldFail: true),
            telegramWebhookTransport: MockTransport(delayNanoseconds: 60_000_000, shouldFail: false)
        )

        var outcomes: [UploadChannelOutcome] = []
        let collector = OutcomeCollector()
        await manager.setOnChannelOutcome { outcome in
            Task { await collector.record(outcome) }
        }

        await manager.enqueue(
            fileURL: tempFile,
            cameraID: UUID(),
            destinations: [.cloud, .ftp, .telegram],
            deleteTempFileWhenDone: true
        )

        await manager.waitUntilAllIdle()
        try await Task.sleep(nanoseconds: 20_000_000)
        outcomes = await collector.allOutcomes()

        XCTAssertEqual(outcomes.count, 3)
        XCTAssertFalse(fm.fileExists(atPath: tempFile.path), "Staged temp file must be deleted only once all 3 channels release refCount")
    }
}

private actor OutcomeCollector {
    private var items: [UploadChannelOutcome] = []
    func record(_ item: UploadChannelOutcome) {
        items.append(item)
    }
    func allOutcomes() -> [UploadChannelOutcome] {
        items
    }
}
