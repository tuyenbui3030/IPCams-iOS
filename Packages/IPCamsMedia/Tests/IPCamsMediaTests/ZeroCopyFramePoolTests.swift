import Foundation
import XCTest
@testable import IPCamsMedia

final class ZeroCopyFramePoolTests: XCTestCase {
    func testSlotReuseAndDynamicResizing() {
        let pool = ZeroCopyFramePool(targetCapacity: 3, initialPreallocateCount: 2, initialSlotBufferBytes: 1024, streamEpoch: 1)

        let p1 = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.0, isKeyFrame: true, data: Data(repeating: 0xAA, count: 512))
        let p2 = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.03, isKeyFrame: false, data: Data(repeating: 0xBB, count: 2048))

        XCTAssertEqual(pool.enqueue(p1), .enqueued)
        XCTAssertEqual(pool.enqueue(p2), .enqueued)
        XCTAssertEqual(pool.stats().readyCount, 2)

        var readBack: [EncodedMediaPacket] = []
        while pool.consumeNext({ slot in
            readBack.append(slot.toEncodedPacket())
        }) {}

        XCTAssertEqual(readBack.count, 2)
        XCTAssertEqual(readBack[0].data, p1.data)
        XCTAssertEqual(readBack[1].data, p2.data)
        XCTAssertEqual(pool.stats().freeCount, 2)
        XCTAssertEqual(pool.stats().readyCount, 0)

        // Dynamic shrink trims excess free slots cleanly
        pool.setTargetCapacity(1)
        XCTAssertEqual(pool.stats().freeCount, 1)
    }

    func testPowerSafeModeDropsNonKeyFrames() {
        let pool = ZeroCopyFramePool(targetCapacity: 4, streamEpoch: 1, powerSafeMode: true)

        let delta = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.1, isKeyFrame: false, data: Data([0x41, 0x01]))
        let idr = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 1.0, isKeyFrame: true, data: Data([0x65, 0x02]))

        XCTAssertEqual(pool.enqueue(delta), .droppedPowerSafe)
        XCTAssertEqual(pool.enqueue(idr), .enqueued)
        XCTAssertEqual(pool.stats().readyCount, 1)
        XCTAssertEqual(pool.stats().droppedCount, 1)
    }

    func testGOPFlushOnNewIDRAndBackpressureDropUntilIDR() {
        let pool = ZeroCopyFramePool(targetCapacity: 2, streamEpoch: 1, powerSafeMode: false, gopFlushEnabled: true)

        let idr1 = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.0, isKeyFrame: true, data: Data([0x65, 0x01]))
        let p1 = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.03, isKeyFrame: false, data: Data([0x41, 0x02]))
        let p2 = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.06, isKeyFrame: false, data: Data([0x41, 0x03]))
        let p3 = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.09, isKeyFrame: false, data: Data([0x41, 0x04]))
        let idr2 = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.12, isKeyFrame: true, data: Data([0x65, 0x05]))

        XCTAssertEqual(pool.enqueue(idr1), .enqueued)
        XCTAssertEqual(pool.enqueue(p1), .enqueued)

        // Pool capacity 2 is now full: p2 exhausts pool and latches dropUntilIDR.
        XCTAssertEqual(pool.enqueue(p2), .droppedPoolExhausted)
        XCTAssertTrue(pool.stats().isDroppingUntilIDR)

        // Even if consumer frees a slot, p3 is still dropped until IDR arrives!
        XCTAssertTrue(pool.consumeNext { _ in })
        XCTAssertEqual(pool.enqueue(p3), .droppedBackpressureUntilIDR)

        // idr2 clears dropUntilIDR AND GOP-flushes stale p1 still in readyQueue!
        XCTAssertEqual(pool.enqueue(idr2), .enqueued)
        XCTAssertFalse(pool.stats().isDroppingUntilIDR)
        XCTAssertEqual(pool.stats().gopFlushCount, 1)
        XCTAssertEqual(pool.stats().readyCount, 1)

        let slot = pool.dequeueReadySlot()
        XCTAssertEqual(slot?.pts, 0.12)
        if let slot { pool.returnSlot(slot) }
    }

    func testStreamEpochGenerationFiltering() {
        let pool = ZeroCopyFramePool(targetCapacity: 4, streamEpoch: 1)

        let staleEpochPacket = EncodedMediaPacket(streamEpoch: 0, codec: .h264, pts: 0.0, isKeyFrame: true, data: Data([0x65]))
        XCTAssertEqual(pool.enqueue(staleEpochPacket), .droppedStaleEpoch)

        let epoch1Packet = EncodedMediaPacket(streamEpoch: 1, codec: .h264, pts: 0.1, isKeyFrame: true, data: Data([0x65]))
        XCTAssertEqual(pool.enqueue(epoch1Packet), .enqueued)

        // Advancing epoch flushes queued packets from epoch 1
        pool.advanceStreamEpoch(to: 2)
        XCTAssertEqual(pool.stats().readyCount, 0)
        XCTAssertEqual(pool.enqueue(epoch1Packet), .droppedStaleEpoch)
    }
}
