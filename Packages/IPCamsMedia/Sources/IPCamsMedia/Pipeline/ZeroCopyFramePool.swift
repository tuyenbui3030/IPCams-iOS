import Foundation
import os

/// Result of attempting to enqueue an encoded packet into `ZeroCopyFramePool`.
public enum FramePoolEnqueueResult: Sendable, Equatable {
    case enqueued
    case droppedStaleEpoch
    case droppedPowerSafe
    case droppedBackpressureUntilIDR
    case droppedPoolExhausted
}

/// Snapshot of `ZeroCopyFramePool` utilization and drop counters.
public struct FramePoolStats: Sendable, Equatable {
    public let targetCapacity: Int
    public let freeCount: Int
    public let readyCount: Int
    public let checkedOutCount: Int
    public let totalAllocatedSlots: Int
    public let enqueuedCount: Int
    public let droppedCount: Int
    public let gopFlushCount: Int
    public let isDroppingUntilIDR: Bool
    public let powerSafeMode: Bool
    public let streamEpoch: UInt64

    public init(
        targetCapacity: Int,
        freeCount: Int,
        readyCount: Int,
        checkedOutCount: Int,
        totalAllocatedSlots: Int,
        enqueuedCount: Int,
        droppedCount: Int,
        gopFlushCount: Int,
        isDroppingUntilIDR: Bool,
        powerSafeMode: Bool,
        streamEpoch: UInt64
    ) {
        self.targetCapacity = targetCapacity
        self.freeCount = freeCount
        self.readyCount = readyCount
        self.checkedOutCount = checkedOutCount
        self.totalAllocatedSlots = totalAllocatedSlots
        self.enqueuedCount = enqueuedCount
        self.droppedCount = droppedCount
        self.gopFlushCount = gopFlushCount
        self.isDroppingUntilIDR = isDroppingUntilIDR
        self.powerSafeMode = powerSafeMode
        self.streamEpoch = streamEpoch
    }
}

/// Reusable mutable packet buffer slot managed by `ZeroCopyFramePool`.
///
/// Internal byte storage grows monotonically to the largest frame seen so far and is reused
/// across frames without per-frame heap allocations.
public final class MutableFrameSlot: @unchecked Sendable {
    public let slotID: Int
    private var buffer: ContiguousArray<UInt8>

    public private(set) var validByteCount: Int = 0
    public private(set) var streamEpoch: UInt64 = 0
    public private(set) var codec: VideoCodecType = .unknown
    public private(set) var pts: TimeInterval = 0
    public private(set) var dts: TimeInterval?
    public private(set) var isKeyFrame: Bool = false
    public private(set) var vps: Data?
    public private(set) var sps: Data?
    public private(set) var pps: Data?
    public private(set) var width: Int?
    public private(set) var height: Int?

    public var capacity: Int {
        buffer.count
    }

    init(slotID: Int, initialCapacity: Int = 65_536) {
        self.slotID = slotID
        self.buffer = ContiguousArray<UInt8>(repeating: 0, count: max(1024, initialCapacity))
    }

    fileprivate func populate(
        streamEpoch: UInt64,
        codec: VideoCodecType,
        pts: TimeInterval,
        dts: TimeInterval?,
        isKeyFrame: Bool,
        payload: Data,
        vps: Data?,
        sps: Data?,
        pps: Data?,
        width: Int?,
        height: Int?
    ) {
        let count = payload.count
        if count > buffer.count {
            // Grow to next power-of-two-ish chunk to minimize future resizes.
            let newCap = max(count, buffer.count * 2)
            buffer = ContiguousArray<UInt8>(repeating: 0, count: newCap)
        }
        if count > 0 {
            payload.withUnsafeBytes { src in
                buffer.withUnsafeMutableBytes { dst in
                    if let srcBase = src.baseAddress, let dstBase = dst.baseAddress {
                        dstBase.copyMemory(from: srcBase, byteCount: count)
                    }
                }
            }
        }
        self.validByteCount = count
        self.streamEpoch = streamEpoch
        self.codec = codec
        self.pts = pts
        self.dts = dts
        self.isKeyFrame = isKeyFrame
        self.vps = vps
        self.sps = sps
        self.pps = pps
        self.width = width
        self.height = height
    }

    fileprivate func resetMetadata() {
        validByteCount = 0
        vps = nil
        sps = nil
        pps = nil
        dts = nil
        width = nil
        height = nil
        isKeyFrame = false
    }

    /// Reads the active payload slice without allocating a new `Data` buffer.
    public func withPayloadBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        let count = validByteCount
        return try buffer.withUnsafeBytes { raw in
            let slice = UnsafeRawBufferPointer(rebasing: raw.prefix(count))
            return try body(slice)
        }
    }

    /// Materializes an `EncodedMediaPacket` copy of this slot's contents.
    public func toEncodedPacket() -> EncodedMediaPacket {
        let data = withPayloadBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return Data() }
            return Data(bytes: base, count: raw.count)
        }
        return EncodedMediaPacket(
            streamEpoch: streamEpoch,
            codec: codec,
            pts: pts,
            dts: dts,
            isKeyFrame: isKeyFrame,
            data: data,
            vps: vps,
            sps: sps,
            pps: pps,
            width: width,
            height: height
        )
    }
}

/// Lock-protected Producer-Consumer ring pool (`freeQueue <-> readyQueue`) eliminating per-frame heap churn.
///
/// Implements:
/// - Dynamic pool sizing (`setTargetCapacity(_:)`)
/// - Power-Safe mode (drops all non-keyframes when enabled)
/// - GOP Flush (flushes stale queued frames when a new IDR keyframe arrives)
/// - Backpressure Drop-until-IDR (drops delta frames until next IDR if `freeQueue` is exhausted)
/// - `streamEpoch` generation filtering
public final class ZeroCopyFramePool: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()

    private var freeQueue: [MutableFrameSlot] = []
    private var readyQueue: [MutableFrameSlot] = []
    private var checkedOutCount: Int = 0
    private var nextSlotID: Int = 0

    private var targetCapacity: Int
    private let initialSlotBufferBytes: Int
    private var streamEpoch: UInt64
    private var powerSafeMode: Bool
    private var gopFlushEnabled: Bool
    private var dropUntilIDR: Bool = false

    private var enqueuedCount: Int = 0
    private var droppedCount: Int = 0
    private var gopFlushCount: Int = 0

    public var onFrameReady: (@Sendable () -> Void)?

    public init(
        targetCapacity: Int = 8,
        initialPreallocateCount: Int? = nil,
        initialSlotBufferBytes: Int = 65_536,
        streamEpoch: UInt64 = 1,
        powerSafeMode: Bool = false,
        gopFlushEnabled: Bool = true
    ) {
        let clampedCap = max(1, targetCapacity)
        self.targetCapacity = clampedCap
        self.initialSlotBufferBytes = max(1024, initialSlotBufferBytes)
        self.streamEpoch = streamEpoch
        self.powerSafeMode = powerSafeMode
        self.gopFlushEnabled = gopFlushEnabled

        let prealloc = min(clampedCap, max(0, initialPreallocateCount ?? clampedCap))
        self.freeQueue.reserveCapacity(clampedCap)
        self.readyQueue.reserveCapacity(clampedCap)
        for _ in 0..<prealloc {
            let slot = MutableFrameSlot(slotID: nextSlotID, initialCapacity: self.initialSlotBufferBytes)
            nextSlotID += 1
            self.freeQueue.append(slot)
        }
    }

    // MARK: - Configuration & Generation Control

    public func setPowerSafeMode(_ enabled: Bool) {
        lock.lock()
        powerSafeMode = enabled
        lock.unlock()
    }

    public func setTargetCapacity(_ newCapacity: Int) {
        let clamped = max(1, newCapacity)
        lock.lock()
        targetCapacity = clamped
        while freeQueue.count + readyQueue.count + checkedOutCount > targetCapacity, !freeQueue.isEmpty {
            freeQueue.removeLast()
        }
        lock.unlock()
    }

    public func advanceStreamEpoch(to newEpoch: UInt64) {
        lock.lock()
        streamEpoch = newEpoch
        dropUntilIDR = false
        flushReadyQueueLocked(countAsDrop: false)
        lock.unlock()
    }

    public func flush() {
        lock.lock()
        dropUntilIDR = false
        flushReadyQueueLocked(countAsDrop: false)
        lock.unlock()
    }

    // MARK: - Producer

    @discardableResult
    public func enqueue(_ packet: EncodedMediaPacket) -> FramePoolEnqueueResult {
        lock.lock()

        guard packet.streamEpoch == streamEpoch else {
            droppedCount += 1
            lock.unlock()
            return .droppedStaleEpoch
        }

        if powerSafeMode && !packet.isKeyFrame {
            droppedCount += 1
            lock.unlock()
            return .droppedPowerSafe
        }

        if dropUntilIDR {
            if !packet.isKeyFrame {
                droppedCount += 1
                lock.unlock()
                return .droppedBackpressureUntilIDR
            }
            dropUntilIDR = false
        }

        if gopFlushEnabled && packet.isKeyFrame && !readyQueue.isEmpty {
            let flushed = flushReadyQueueLocked(countAsDrop: true)
            gopFlushCount += flushed
        }

        let slot: MutableFrameSlot
        if !freeQueue.isEmpty {
            slot = freeQueue.removeFirst()
        } else if freeQueue.count + readyQueue.count + checkedOutCount < targetCapacity {
            slot = MutableFrameSlot(slotID: nextSlotID, initialCapacity: initialSlotBufferBytes)
            nextSlotID += 1
        } else {
            dropUntilIDR = true
            droppedCount += 1
            lock.unlock()
            return .droppedPoolExhausted
        }

        let capturedEpoch = streamEpoch
        lock.unlock()

        // Populate buffer outside lock so memcpy never stalls consumers.
        slot.populate(
            streamEpoch: packet.streamEpoch,
            codec: packet.codec,
            pts: packet.pts,
            dts: packet.dts,
            isKeyFrame: packet.isKeyFrame,
            payload: packet.data,
            vps: packet.vps,
            sps: packet.sps,
            pps: packet.pps,
            width: packet.width,
            height: packet.height
        )

        lock.lock()
        guard streamEpoch == capturedEpoch else {
            slot.resetMetadata()
            returnSlotToFreeQueueLocked(slot)
            droppedCount += 1
            lock.unlock()
            return .droppedStaleEpoch
        }
        readyQueue.append(slot)
        enqueuedCount += 1
        let callback = onFrameReady
        lock.unlock()

        callback?()
        return .enqueued
    }

    // MARK: - Consumer

    /// Checks out the next ready slot. Caller MUST return it via `returnSlot(_:)`.
    public func dequeueReadySlot() -> MutableFrameSlot? {
        lock.lock()
        defer { lock.unlock() }
        while !readyQueue.isEmpty {
            let slot = readyQueue.removeFirst()
            if slot.streamEpoch == streamEpoch {
                checkedOutCount += 1
                return slot
            }
            slot.resetMetadata()
            returnSlotToFreeQueueLocked(slot)
        }
        return nil
    }

    /// Returns a previously dequeued slot back to the free queue (or trims if pool shrunk).
    public func returnSlot(_ slot: MutableFrameSlot) {
        slot.resetMetadata()
        lock.lock()
        checkedOutCount = max(0, checkedOutCount - 1)
        returnSlotToFreeQueueLocked(slot)
        lock.unlock()
    }

    /// Convenience helper that checks out one ready slot, runs `body`, and always returns the slot.
    @discardableResult
    public func consumeNext(_ body: (MutableFrameSlot) throws -> Void) rethrows -> Bool {
        guard let slot = dequeueReadySlot() else {
            return false
        }
        defer { returnSlot(slot) }
        try body(slot)
        return true
    }

    public func stats() -> FramePoolStats {
        lock.lock()
        defer { lock.unlock() }
        return FramePoolStats(
            targetCapacity: targetCapacity,
            freeCount: freeQueue.count,
            readyCount: readyQueue.count,
            checkedOutCount: checkedOutCount,
            totalAllocatedSlots: freeQueue.count + readyQueue.count + checkedOutCount,
            enqueuedCount: enqueuedCount,
            droppedCount: droppedCount,
            gopFlushCount: gopFlushCount,
            isDroppingUntilIDR: dropUntilIDR,
            powerSafeMode: powerSafeMode,
            streamEpoch: streamEpoch
        )
    }

    // MARK: - Private

    @discardableResult
    private func flushReadyQueueLocked(countAsDrop: Bool) -> Int {
        let count = readyQueue.count
        guard count > 0 else { return 0 }
        if countAsDrop {
            droppedCount += count
        }
        for slot in readyQueue {
            slot.resetMetadata()
            returnSlotToFreeQueueLocked(slot)
        }
        readyQueue.removeAll(keepingCapacity: true)
        return count
    }

    private func returnSlotToFreeQueueLocked(_ slot: MutableFrameSlot) {
        let total = freeQueue.count + readyQueue.count + checkedOutCount
        if total < targetCapacity {
            freeQueue.append(slot)
        }
        // Else drop reference so excess slots can be reclaimed after targetCapacity shrink.
    }
}
