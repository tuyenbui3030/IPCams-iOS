import Foundation
import IPCamsCore
import os

/// Independent upload worker channels in `FanOutUploadManager`.
public enum UploadChannel: String, Codable, Sendable, CaseIterable, Hashable {
    case cloud
    case ftp
    case telegramWebhook
}

/// Job payload dispatched to each selected `UploadChannel`.
public struct FanOutUploadJob: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let cameraID: UUID
    public let fileURL: URL
    public let destinationMask: UploadDestinationMask
    public let metadata: [String: String]
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        cameraID: UUID,
        fileURL: URL,
        destinationMask: UploadDestinationMask,
        metadata: [String: String] = [:],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.cameraID = cameraID
        self.fileURL = fileURL
        self.destinationMask = destinationMask
        self.metadata = metadata
        self.createdAt = createdAt
    }

    public var targetChannels: [UploadChannel] {
        var channels: [UploadChannel] = []
        if destinationMask.contains(.cloud) {
            channels.append(.cloud)
        }
        if destinationMask.contains(.ftp) {
            channels.append(.ftp)
        }
        if destinationMask.contains(.telegram) || destinationMask.contains(.webhook) {
            channels.append(.telegramWebhook)
        }
        return channels
    }
}

/// Result emitted when a single channel finishes uploading a staged file.
public struct UploadChannelOutcome: Sendable, Equatable {
    public let jobID: UUID
    public let channel: UploadChannel
    public let fileURL: URL
    public let succeeded: Bool
    public let errorDescription: String?

    public init(
        jobID: UUID,
        channel: UploadChannel,
        fileURL: URL,
        succeeded: Bool,
        errorDescription: String? = nil
    ) {
        self.jobID = jobID
        self.channel = channel
        self.fileURL = fileURL
        self.succeeded = succeeded
        self.errorDescription = errorDescription
    }
}

/// Pluggable transport backend for a fan-out upload channel.
public protocol UploadChannelTransport: Sendable {
    func upload(job: FanOutUploadJob, channel: UploadChannel) async throws
}

/// Default Cloud / iCloud Drive transport staging clips into the ubiquity container or configured local mirror.
public struct CloudDriveUploadTransport: UploadChannelTransport, Sendable {
    public let containerIdentifier: String?
    public let fallbackDirectory: URL?

    public init(containerIdentifier: String? = nil, fallbackDirectory: URL? = nil) {
        self.containerIdentifier = containerIdentifier
        self.fallbackDirectory = fallbackDirectory
    }

    public func upload(job: FanOutUploadJob, channel: UploadChannel) async throws {
        let fm = FileManager.default
        let rootDir: URL
        if let ubiquity = fm.url(forUbiquityContainerIdentifier: containerIdentifier) {
            rootDir = ubiquity.appendingPathComponent("Documents/IPCams", isDirectory: true)
        } else if let fallbackDirectory {
            rootDir = fallbackDirectory
        } else {
            throw NSError(
                domain: "IPCamsMedia.CloudDriveUploadTransport",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "iCloud Drive container unavailable"]
            )
        }

        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        let dest = rootDir.appendingPathComponent(job.fileURL.lastPathComponent)
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.copyItem(at: job.fileURL, to: dest)
    }
}

/// Default Telegram Bot / Webhook HTTP POST upload transport.
public struct WebhookTelegramUploadTransport: UploadChannelTransport, Sendable {
    public let endpointURL: URL?
    public let telegramBotToken: String?
    public let telegramChatID: String?

    public init(
        endpointURL: URL? = nil,
        telegramBotToken: String? = nil,
        telegramChatID: String? = nil
    ) {
        self.endpointURL = endpointURL
        self.telegramBotToken = telegramBotToken
        self.telegramChatID = telegramChatID
    }

    public func upload(job: FanOutUploadJob, channel: UploadChannel) async throws {
        let targetURL: URL
        if let token = telegramBotToken, !token.isEmpty,
           let chatID = telegramChatID, !chatID.isEmpty,
           job.destinationMask.contains(.telegram),
           let tgURL = URL(string: "https://api.telegram.org/bot\(token)/sendVideo?chat_id=\(chatID)") {
            targetURL = tgURL
        } else if let endpointURL {
            targetURL = endpointURL
        } else {
            throw NSError(
                domain: "IPCamsMedia.WebhookTelegramUploadTransport",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing Telegram or Webhook endpoint configuration"]
            )
        }

        let boundary = "IPCams-\(UUID().uuidString)"
        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let fileData = try Data(contentsOf: job.fileURL)
        var body = Data()
        let fieldName = job.destinationMask.contains(.telegram) ? "video" : "file"
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(job.fileURL.lastPathComponent)\"\r\n".utf8))
        body.append(Data("Content-Type: video/mp4\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let (_, response) = try await URLSession.shared.upload(for: request, from: body)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "IPCamsMedia.WebhookTelegramUploadTransport",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Upload failed with HTTP \(http.statusCode)"]
            )
        }
    }
}

/// Atomic reference counter tracking staged temp clip files across the 3 fan-out channels.
/// Deletes the staged file ONLY when `refCount` reaches `0`.
public final class StagedClipReferenceTracker: @unchecked Sendable {
    private struct Entry {
        var refCount: Int
        let deleteOnZero: Bool
    }

    private let lock = OSAllocatedUnfairLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    public func register(fileURL: URL, initialRefCount: Int, deleteOnZero: Bool) {
        let key = fileURL.standardizedFileURL.path
        lock.lock()
        if initialRefCount <= 0 {
            entries.removeValue(forKey: key)
            lock.unlock()
            if deleteOnZero {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        entries[key] = Entry(refCount: initialRefCount, deleteOnZero: deleteOnZero)
        lock.unlock()
    }

    public func currentRefCount(for fileURL: URL) -> Int {
        let key = fileURL.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        return entries[key]?.refCount ?? 0
    }

    /// Decrements the reference count for `fileURL` and deletes the file if it reaches 0.
    /// Returns the remaining reference count.
    @discardableResult
    public func release(fileURL: URL) -> Int {
        let key = fileURL.standardizedFileURL.path
        lock.lock()
        guard var entry = entries[key] else {
            lock.unlock()
            return 0
        }
        entry.refCount -= 1
        if entry.refCount <= 0 {
            entries.removeValue(forKey: key)
            let shouldDelete = entry.deleteOnZero
            lock.unlock()
            if shouldDelete {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return 0
        } else {
            entries[key] = entry
            let remaining = entry.refCount
            lock.unlock()
            return remaining
        }
    }
}

/// Actor managing 3 independent upload channels (Cloud/iCloud Drive, FTP/FTPS, Telegram/Webhook)
/// with atomic reference counting on staged temp clip files.
public actor FanOutUploadManager {
    private var transports: [UploadChannel: any UploadChannelTransport]
    private var channelQueues: [UploadChannel: [FanOutUploadJob]] = [
        .cloud: [],
        .ftp: [],
        .telegramWebhook: []
    ]
    private var activeWorkers: [UploadChannel: Task<Void, Never>] = [:]
    private let referenceTracker = StagedClipReferenceTracker()

    private var outcomeHandler: (@Sendable (UploadChannelOutcome) -> Void)?

    public init(
        cloudTransport: (any UploadChannelTransport)? = nil,
        ftpTransport: (any UploadChannelTransport)? = nil,
        telegramWebhookTransport: (any UploadChannelTransport)? = nil
    ) {
        var map: [UploadChannel: any UploadChannelTransport] = [:]
        if let cloudTransport { map[.cloud] = cloudTransport }
        if let ftpTransport { map[.ftp] = ftpTransport }
        if let telegramWebhookTransport { map[.telegramWebhook] = telegramWebhookTransport }
        self.transports = map
    }

    public func setTransport(_ transport: any UploadChannelTransport, for channel: UploadChannel) {
        transports[channel] = transport
    }

    public func setOnChannelOutcome(_ handler: (@Sendable (UploadChannelOutcome) -> Void)?) {
        self.outcomeHandler = handler
    }

    public func refCount(for fileURL: URL) -> Int {
        referenceTracker.currentRefCount(for: fileURL)
    }

    /// Enqueues a staged recording clip across all selected upload channels (`cloud`, `ftp`, `telegramWebhook`).
    /// Slow or failing channels never block local recording or other channels.
    @discardableResult
    public func enqueue(
        fileURL: URL,
        cameraID: UUID,
        destinations: UploadDestinationMask,
        metadata: [String: String] = [:],
        deleteTempFileWhenDone: Bool = true
    ) -> FanOutUploadJob {
        let job = FanOutUploadJob(
            cameraID: cameraID,
            fileURL: fileURL,
            destinationMask: destinations,
            metadata: metadata
        )
        let channels = job.targetChannels
        referenceTracker.register(
            fileURL: fileURL,
            initialRefCount: channels.count,
            deleteOnZero: deleteTempFileWhenDone
        )

        for channel in channels {
            channelQueues[channel, default: []].append(job)
            ensureWorkerRunning(for: channel)
        }
        return job
    }

    /// Waits until all 3 independent channel queues have drained.
    public func waitUntilAllIdle() async {
        while true {
            let workers = Array(activeWorkers.values)
            if workers.isEmpty {
                let anyPending = channelQueues.values.contains { !$0.isEmpty }
                if !anyPending { break }
            }
            for worker in workers {
                await worker.value
            }
            let stillPending = channelQueues.values.contains { !$0.isEmpty }
            if !stillPending && activeWorkers.isEmpty {
                break
            }
        }
    }

    public func cancelAll() {
        for (_, task) in activeWorkers {
            task.cancel()
        }
        activeWorkers.removeAll()
        for channel in UploadChannel.allCases {
            let pending = channelQueues[channel] ?? []
            channelQueues[channel] = []
            for job in pending {
                referenceTracker.release(fileURL: job.fileURL)
            }
        }
    }

    // MARK: - Independent Per-Channel Worker Loops

    private func ensureWorkerRunning(for channel: UploadChannel) {
        guard activeWorkers[channel] == nil else { return }
        activeWorkers[channel] = Task { [weak self] in
            guard let self else { return }
            await self.runWorkerLoop(for: channel)
        }
    }

    private func runWorkerLoop(for channel: UploadChannel) async {
        while !Task.isCancelled {
            guard var queue = channelQueues[channel], !queue.isEmpty else {
                activeWorkers.removeValue(forKey: channel)
                return
            }
            let job = queue.removeFirst()
            channelQueues[channel] = queue

            let transport = transports[channel]
            let outcome: UploadChannelOutcome
            if let transport {
                do {
                    try await transport.upload(job: job, channel: channel)
                    outcome = UploadChannelOutcome(
                        jobID: job.id,
                        channel: channel,
                        fileURL: job.fileURL,
                        succeeded: true
                    )
                } catch {
                    outcome = UploadChannelOutcome(
                        jobID: job.id,
                        channel: channel,
                        fileURL: job.fileURL,
                        succeeded: false,
                        errorDescription: error.localizedDescription
                    )
                }
            } else {
                outcome = UploadChannelOutcome(
                    jobID: job.id,
                    channel: channel,
                    fileURL: job.fileURL,
                    succeeded: false,
                    errorDescription: "No transport configured for \(channel.rawValue)"
                )
            }

            referenceTracker.release(fileURL: job.fileURL)
            outcomeHandler?(outcome)
        }
        activeWorkers.removeValue(forKey: channel)
    }
}
