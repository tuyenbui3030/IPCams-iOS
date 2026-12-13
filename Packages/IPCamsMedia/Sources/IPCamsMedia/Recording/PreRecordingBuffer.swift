import Foundation
import os

/// Bounded GOP-aligned circular ring buffer storing the last `N` seconds of `EncodedMediaPacket`s
/// so motion/AI triggers can flush pre-roll video starting cleanly on an IDR keyframe.
public final class PreRecordingBuffer: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var packets: [EncodedMediaPacket] = []
    private var totalBytes: Int = 0

    public var maxDurationSeconds: TimeInterval
    public let maxBytes: Int
    public let maxPackets: Int

    public init(
        maxDurationSeconds: TimeInterval = 5.0,
        maxBytes: Int = 16 * 1024 * 1024,
        maxPackets: Int = 600
    ) {
        self.maxDurationSeconds = max(0, maxDurationSeconds)
        self.maxBytes = max(64 * 1024, maxBytes)
        self.maxPackets = max(10, maxPackets)
    }

    public func setMaxDurationSeconds(_ seconds: TimeInterval) {
        lock.lock()
        maxDurationSeconds = max(0, seconds)
        trimLocked()
        lock.unlock()
    }

    public func append(_ packet: EncodedMediaPacket) {
        lock.lock()
        defer { lock.unlock() }

        guard maxDurationSeconds > 0 else { return }

        // If streamEpoch changed, discard packets from previous epoch.
        if let last = packets.last, last.streamEpoch != packet.streamEpoch {
            packets.removeAll(keepingCapacity: true)
            totalBytes = 0
        }

        // Do not buffer leading delta frames before the first IDR keyframe.
        if packets.isEmpty && !packet.isKeyFrame {
            return
        }

        packets.append(packet)
        totalBytes += packet.data.count
        trimLocked()
    }

    /// Returns a slice guaranteed to start on an IDR keyframe (`isKeyFrame == true`),
    /// optionally clearing the ring buffer after draining.
    public func drainIDRAligned(clear: Bool = false) -> [EncodedMediaPacket] {
        lock.lock()
        defer {
            if clear {
                packets.removeAll(keepingCapacity: true)
                totalBytes = 0
            }
            lock.unlock()
        }

        guard let firstIDR = packets.firstIndex(where: { $0.isKeyFrame }) else {
            return []
        }
        return Array(packets[firstIDR...])
    }

    public func clear() {
        lock.lock()
        packets.removeAll(keepingCapacity: true)
        totalBytes = 0
        lock.unlock()
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return packets.count
    }

    public var bufferedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalBytes
    }

    public var bufferedDurationSeconds: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        guard let first = packets.first, let last = packets.last else { return 0 }
        return max(0, last.pts - first.pts)
    }

    // MARK: - Private

    private func trimLocked() {
        guard !packets.isEmpty else { return }
        let newestPTS = packets[packets.count - 1].pts

        // Collect all IDR indices so we always trim on whole-GOP boundaries.
        while packets.count > 1 {
            // Find the second IDR keyframe (the start of the next GOP).
            guard let secondIDR = packets.dropFirst().firstIndex(where: { $0.isKeyFrame }) else {
                // Only one GOP in buffer: only evict if hard memory/packet cap is exceeded.
                if totalBytes > maxBytes || packets.count > maxPackets {
                    packets.removeAll(keepingCapacity: true)
                    totalBytes = 0
                }
                break
            }

            let spanIfDropped = newestPTS - packets[secondIDR].pts
            let overDuration = spanIfDropped >= maxDurationSeconds
            let overMemory = totalBytes > maxBytes || packets.count > maxPackets

            if overDuration || overMemory {
                let removed = packets[..<secondIDR]
                for pkt in removed {
                    totalBytes -= pkt.data.count
                }
                packets.removeFirst(secondIDR)
            } else {
                break
            }
        }
    }
}
