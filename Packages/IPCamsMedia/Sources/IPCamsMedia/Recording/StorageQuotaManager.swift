import Foundation

/// Descriptor of a locally stored recording file evaluated by `StorageQuotaManager`.
public struct StoredRecordingItem: Sendable, Equatable {
    public let url: URL
    public let byteSize: Int64
    public let createdAt: Date
    public let isPinned: Bool

    public init(url: URL, byteSize: Int64, createdAt: Date, isPinned: Bool) {
        self.url = url
        self.byteSize = byteSize
        self.createdAt = createdAt
        self.isPinned = isPinned
    }
}

/// Summary of a quota enforcement pass.
public struct QuotaEnforcementResult: Sendable, Equatable {
    public let deletedURLs: [URL]
    public let reclaimedBytes: Int64
    public let remainingBytes: Int64
    public let pinnedBytes: Int64

    public init(
        deletedURLs: [URL],
        reclaimedBytes: Int64,
        remainingBytes: Int64,
        pinnedBytes: Int64
    ) {
        self.deletedURLs = deletedURLs
        self.reclaimedBytes = reclaimedBytes
        self.remainingBytes = remainingBytes
        self.pinnedBytes = pinnedBytes
    }
}

/// Enforces `localQuotaMB` per recordings directory by evicting the oldest unpinned files
/// (FIFO) while strictly protecting pinned recordings.
public actor StorageQuotaManager {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    /// Scans `directoryURL` (non-recursively) and deletes oldest unpinned files until total size <= `quotaMB`.
    ///
    /// - Parameters:
    ///   - directoryURL: Directory containing recorded `.mp4`/`.mov`/thumbnail files.
    ///   - quotaMB: Maximum allowed storage in megabytes (`1 MB = 1_048_576 bytes`).
    ///   - pinnedPaths: File paths or standardized URLs that MUST NOT be auto-deleted.
    ///   - allowedExtensions: Optional extension filter (e.g., `["mp4", "mov"]`); `nil` checks all regular files.
    @discardableResult
    public func enforceQuota(
        in directoryURL: URL,
        quotaMB: Int,
        pinnedPaths: Set<String> = [],
        allowedExtensions: Set<String>? = nil
    ) throws -> QuotaEnforcementResult {
        let quotaBytes = Int64(max(0, quotaMB)) * 1_048_576
        let normalizedPinned = Set(pinnedPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })

        let items = try listRecordings(
            in: directoryURL,
            pinnedStandardizedPaths: normalizedPinned,
            allowedExtensions: allowedExtensions
        )

        var totalBytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
        let pinnedBytes = items.filter(\.isPinned).reduce(Int64(0)) { $0 + $1.byteSize }

        guard totalBytes > quotaBytes else {
            return QuotaEnforcementResult(
                deletedURLs: [],
                reclaimedBytes: 0,
                remainingBytes: totalBytes,
                pinnedBytes: pinnedBytes
            )
        }

        // Sort unpinned items oldest-first (FIFO), breaking ties deterministically by filename.
        let evictable = items
            .filter { !$0.isPinned }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.url.lastPathComponent < rhs.url.lastPathComponent
            }

        var deletedURLs: [URL] = []
        var reclaimedBytes: Int64 = 0

        for item in evictable {
            guard totalBytes > quotaBytes else { break }
            try fileManager.removeItem(at: item.url)
            totalBytes -= item.byteSize
            reclaimedBytes += item.byteSize
            deletedURLs.append(item.url)
        }

        return QuotaEnforcementResult(
            deletedURLs: deletedURLs,
            reclaimedBytes: reclaimedBytes,
            remainingBytes: max(0, totalBytes),
            pinnedBytes: pinnedBytes
        )
    }

    public func listRecordings(
        in directoryURL: URL,
        pinnedStandardizedPaths: Set<String> = [],
        allowedExtensions: Set<String>? = nil
    ) throws -> [StoredRecordingItem] {
        guard fileManager.fileExists(atPath: directoryURL.path) else {
            return []
        }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey
        ]
        let urls = try fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )

        var items: [StoredRecordingItem] = []
        for url in urls {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true else { continue }
            if let allowedExtensions,
               !allowedExtensions.contains(url.pathExtension.lowercased()) {
                continue
            }

            let size = Int64(values.fileSize ?? 0)
            let createdAt = values.creationDate ?? values.contentModificationDate ?? Date.distantPast
            let standardized = url.standardizedFileURL.path
            let isPinned = pinnedStandardizedPaths.contains(standardized)
                || pinnedStandardizedPaths.contains(url.lastPathComponent)

            items.append(
                StoredRecordingItem(
                    url: url,
                    byteSize: size,
                    createdAt: createdAt,
                    isPinned: isPinned
                )
            )
        }
        return items
    }
}
