import AVFoundation
import CoreGraphics
import Foundation
import IPCamsCore
import IPCamsNetwork
import Observation
import os

/// Lock-protected task handle container allowing safe cancellation from `deinit`.
private final class SessionTaskRegistry: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var tasks: [String: Task<Void, Never>] = [:]

    func set(_ task: Task<Void, Never>?, forKey key: String) {
        lock.lock()
        let old = tasks.removeValue(forKey: key)
        if let task {
            tasks[key] = task
        }
        lock.unlock()
        old?.cancel()
    }

    func cancelAll() {
        lock.lock()
        let all = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for task in all {
            task.cancel()
        }
    }
}

/// Thread-safe sliding-window metrics accumulator updated on the media pipeline and sampled onto `@MainActor`.
private final class MetricsAccumulator: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var windowStart: Date = Date()
    private var receivedPacketsInWindow: Int = 0
    private var renderedFramesInWindow: Int = 0
    private var bytesInWindow: Int64 = 0
    private var droppedFramesTotal: Int = 0
    private var activeTier: DecoderTier = .directSurface
    private var lastFrameAt: Date?

    func recordReceivedPacket(byteCount: Int, now: Date = Date()) {
        lock.lock()
        rollWindowIfNeededLocked(now: now)
        receivedPacketsInWindow += 1
        bytesInWindow += Int64(byteCount)
        lock.unlock()
    }

    func recordRenderedFrame(now: Date = Date()) {
        lock.lock()
        rollWindowIfNeededLocked(now: now)
        renderedFramesInWindow += 1
        lastFrameAt = now
        lock.unlock()
    }

    func recordDroppedFrames(_ count: Int = 1) {
        lock.lock()
        droppedFramesTotal += max(0, count)
        lock.unlock()
    }

    func setActiveTier(_ tier: DecoderTier) {
        lock.lock()
        activeTier = tier
        lock.unlock()
    }

    func snapshot(now: Date = Date()) -> StreamMetrics {
        lock.lock()
        defer { lock.unlock() }
        let elapsed = max(0.25, now.timeIntervalSince(windowStart))
        let fpsRecv = Double(receivedPacketsInWindow) / elapsed
        let fpsRend = Double(renderedFramesInWindow) / elapsed
        let kbps = (Double(bytesInWindow) * 8.0) / elapsed / 1000.0
        return StreamMetrics(
            fpsReceived: fpsRecv,
            fpsRendered: fpsRend,
            droppedFrames: droppedFramesTotal,
            bitrateKbps: kbps,
            activeDecoderTier: activeTier,
            lastFrameAt: lastFrameAt
        )
    }

    func reset() {
        lock.lock()
        windowStart = Date()
        receivedPacketsInWindow = 0
        renderedFramesInWindow = 0
        bytesInWindow = 0
        droppedFramesTotal = 0
        lastFrameAt = nil
        lock.unlock()
    }

    private func rollWindowIfNeededLocked(now: Date) {
        if now.timeIntervalSince(windowStart) >= 2.0 {
            windowStart = now
            receivedPacketsInWindow = 0
            renderedFramesInWindow = 0
            bytesInWindow = 0
        }
    }
}

/// Per-camera `@Observable` `@MainActor` session controller orchestrating:
/// `HomeAwayNetworkResolver` -> Transport (`RTSPClient` / MJPEG / Snapshot / HLS)
/// -> `ZeroCopyFramePool` -> `ThreeTierDecoderCoordinator`
/// -> Recording (`PassthroughMP4Recorder` / `PreRecordingBuffer` / `FanOutUploadManager` / `StorageQuotaManager`)
/// & Analytics taps (`DecodedVideoFrame`, `AudioPCMFrame`, ONVIF metadata).
@Observable
@MainActor
public final class CameraSessionController {
    // MARK: - Observable UI State

    public private(set) var config: CameraConfig
    public private(set) var connectionState: ConnectionState = .idle
    public private(set) var metrics: StreamMetrics = StreamMetrics()
    public private(set) var activeStreamProfile: StreamProfile = .main
    public private(set) var resolvedRoute: NetworkRouteKind?
    public private(set) var isRecording: Bool = false
    public private(set) var isAudioMuted: Bool = true
    public private(set) var isPushToTalkActive: Bool = false
    public private(set) var latestSnapshotCGImage: CGImage?
    public private(set) var lastErrorMessage: String?

    // MARK: - Exposed Subsystems for SwiftUI Views

    public let directRenderer: DirectSampleBufferRenderer
    public let hlsAdapter: HLSStreamAdapter
    public let audioEngine: CameraAudioEngine
    public let framePool: ZeroCopyFramePool
    public let preRecordingBuffer: PreRecordingBuffer

    // MARK: - Dependencies & Pipelines

    private let networkResolver: HomeAwayNetworkResolver
    private let decoderCoordinator: ThreeTierDecoderCoordinator
    private let recorder: PassthroughMP4Recorder?
    private let quotaManager: StorageQuotaManager?
    private let uploadManager: FanOutUploadManager?
    private let passwordProvider: (@Sendable (CameraConfig) async -> String?)?

    private let tasks = SessionTaskRegistry()
    private let metricsAccumulator = MetricsAccumulator()

    private var rtspClient: RTSPClient?
    private var currentEpoch: UInt64 = 0
    private var appSettings: AppSettings
    private var routingRequirements: DecoderRoutingRequirements
    private var password: String?
    private var activeTransportError: Error?

    // Viewport-aware profile tracking
    private var lastGridTileCount: Int = 1
    private var lastZoomScale: CGFloat = 1.0

    // Analytics & App Taps
    @ObservationIgnored
    public var onDecodedFrame: (@Sendable (DecodedVideoFrame) -> Void)?
    @ObservationIgnored
    public var onAudioPCMFrame: (@Sendable (AudioPCMFrame) -> Void)?
    @ObservationIgnored
    public var onONVIFMetadata: (@Sendable (Data, TimeInterval) -> Void)?

    public init(
        config: CameraConfig,
        appSettings: AppSettings = .default,
        networkResolver: HomeAwayNetworkResolver = HomeAwayNetworkResolver(),
        recordingsDirectory: URL? = nil,
        quotaManager: StorageQuotaManager? = StorageQuotaManager(),
        uploadManager: FanOutUploadManager? = nil,
        softwareBridge: SoftwareDecoderBridge? = nil,
        passwordProvider: (@Sendable (CameraConfig) async -> String?)? = nil
    ) {
        self.config = config
        self.appSettings = appSettings
        self.networkResolver = networkResolver
        self.quotaManager = quotaManager
        self.uploadManager = uploadManager
        self.passwordProvider = passwordProvider

        let direct = DirectSampleBufferRenderer()
        self.directRenderer = direct
        self.hlsAdapter = HLSStreamAdapter()
        self.audioEngine = CameraAudioEngine(cameraID: config.id)
        self.framePool = ZeroCopyFramePool(
            targetCapacity: 10,
            powerSafeMode: appSettings.powerSafeMode
        )
        self.preRecordingBuffer = PreRecordingBuffer(
            maxDurationSeconds: TimeInterval(config.recording.preRecordSeconds)
        )

        let reqs = DecoderRoutingRequirements(
            preference: appSettings.defaultDecoderPreference,
            motionDetectionEnabled: config.motion.enabled,
            aiDetectionEnabled: config.ai.enabled,
            burnTimestampEnabled: config.recording.burnTimestamp,
            snapshotRequested: false
        )
        self.routingRequirements = reqs

        let vtDecoder = VideoToolboxDecoder(
            cameraID: config.id,
            outputFormat: .nv12,
            extractLumaPlaneForAnalytics: true
        )
        self.decoderCoordinator = ThreeTierDecoderCoordinator(
            cameraID: config.id,
            directRenderer: direct,
            videoToolboxDecoder: vtDecoder,
            softwareBridge: softwareBridge,
            requirements: reqs
        )

        if let recordingsDirectory {
            self.recorder = PassthroughMP4Recorder(
                cameraID: config.id,
                outputDirectory: recordingsDirectory,
                settings: config.recording
            )
        } else {
            self.recorder = nil
        }

        self.isAudioMuted = !config.audioEnabled
        self.audioEngine.setMuted(!config.audioEnabled)
        self.hlsAdapter.setMuted(!config.audioEnabled)
        self.audioEngine.configureBackgroundAudioSession(enabled: appSettings.backgroundAudioEnabled)
        self.activeStreamProfile = Self.resolveEffectiveProfile(
            requested: config.streamProfile,
            hasSubStream: !(config.subStreamPath?.isEmpty ?? true),
            gridTileCount: 1,
            zoomScale: 1.0
        )
    }

    deinit {
        tasks.cancelAll()
    }

    // MARK: - Lifecycle

    public func start() {
        guard connectionState == .idle || {
            if case .failed = connectionState { return true }
            return false
        }() else {
            return
        }

        tasks.cancelAll()
        metricsAccumulator.reset()
        connectionState = .connecting
        lastErrorMessage = nil

        let sessionTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runSessionLoop()
        }
        tasks.set(sessionTask, forKey: "session")

        let metricsTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runMetricsAndWatchdogLoop()
        }
        tasks.set(metricsTask, forKey: "metrics")
    }

    public func stop() async {
        tasks.cancelAll()
        await disconnectCurrentTransport()
        _ = await stopRecording()
        audioEngine.stop()
        hlsAdapter.stop()
        directRenderer.reset(streamEpoch: nil)
        connectionState = .idle
    }

    public func reconnect() {
        tasks.cancelAll()
        connectionState = .reconnecting(attempt: 1)
        let sessionTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.disconnectCurrentTransport()
            await self.runSessionLoop()
        }
        tasks.set(sessionTask, forKey: "session")

        let metricsTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runMetricsAndWatchdogLoop()
        }
        tasks.set(metricsTask, forKey: "metrics")
    }

    // MARK: - Runtime Controls

    public func updateConfig(_ newConfig: CameraConfig) async {
        let transportChanged = newConfig.protocolMode != config.protocolMode
            || newConfig.homeEndpoint != config.homeEndpoint
            || newConfig.remoteEndpoint != config.remoteEndpoint
            || newConfig.mainStreamPath != config.mainStreamPath
            || newConfig.subStreamPath != config.subStreamPath
            || newConfig.streamProfile != config.streamProfile

        self.config = newConfig
        self.preRecordingBuffer.setMaxDurationSeconds(TimeInterval(newConfig.recording.preRecordSeconds))
        await self.recorder?.updateSettings(newConfig.recording)

        self.routingRequirements.motionDetectionEnabled = newConfig.motion.enabled
        self.routingRequirements.aiDetectionEnabled = newConfig.ai.enabled
        self.routingRequirements.burnTimestampEnabled = newConfig.recording.burnTimestamp
        await self.decoderCoordinator.updateRequirements(self.routingRequirements)

        if transportChanged && connectionState != .idle {
            reconnect()
        }
    }

    public func updateAppSettings(_ newSettings: AppSettings) async {
        self.appSettings = newSettings
        framePool.setPowerSafeMode(newSettings.powerSafeMode)
        audioEngine.configureBackgroundAudioSession(enabled: newSettings.backgroundAudioEnabled)
        routingRequirements.preference = newSettings.defaultDecoderPreference
        await decoderCoordinator.updateRequirements(routingRequirements)
    }

    /// Adjusts Main vs Sub stream profile automatically based on grid tile count and pinch-zoom scale.
    public func updateViewport(gridTileCount: Int, zoomScale: CGFloat) {
        lastGridTileCount = max(1, gridTileCount)
        lastZoomScale = max(1.0, zoomScale)

        let nextProfile = Self.resolveEffectiveProfile(
            requested: config.streamProfile,
            hasSubStream: !(config.subStreamPath?.isEmpty ?? true),
            gridTileCount: lastGridTileCount,
            zoomScale: lastZoomScale
        )
        if nextProfile != activeStreamProfile {
            activeStreamProfile = nextProfile
            if connectionState == .live {
                reconnect()
            }
        }
    }

    public func setAudioMuted(_ muted: Bool) {
        isAudioMuted = muted
        audioEngine.setMuted(muted)
        hlsAdapter.setMuted(muted)
        if !muted {
            configurePlaybackAudioSessionIfNeeded()
        }
    }

    private func configurePlaybackAudioSessionIfNeeded() {
        #if os(iOS)
        guard !isPushToTalkActive else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // Audio session configuration can fail when backgrounded without audio entitlement; ignore safely.
        }
        #endif
    }

    public func setSoftwareAudioGain(_ gain: Float) {
        audioEngine.setSoftwareGain(gain)
    }

    public func setAudioSquelch(enabled: Bool, thresholdDB: Float = -48.0) {
        audioEngine.setSquelch(enabled: enabled, thresholdDB: thresholdDB)
    }

    public func startPushToTalk() throws {
        try audioEngine.startPushToTalk()
        isPushToTalkActive = true
    }

    public func stopPushToTalk() {
        audioEngine.stopPushToTalk()
        isPushToTalkActive = false
    }

    public func setPiPActive(_ active: Bool) {
        directRenderer.setPiPActive(active)
    }

    // MARK: - Recording Controls

    public func startRecording(flushPreRoll: Bool = true) async throws {
        guard let recorder else { return }
        try await recorder.startRecording()
        isRecording = true
        if flushPreRoll {
            let preRoll = preRecordingBuffer.drainIDRAligned(clear: false)
            if !preRoll.isEmpty {
                try await recorder.flushPreRecordingPackets(preRoll)
            }
        }
    }

    @discardableResult
    public func stopRecording() async -> RecordedSegmentInfo? {
        guard let recorder else {
            isRecording = false
            return nil
        }
        let info = await recorder.stopRecording()
        isRecording = false
        if let info {
            await handleCompletedSegment(info)
        }
        return info
    }

    // MARK: - Core Pipeline Loops

    private func runSessionLoop() async {
        await wireCallbacks()

        var attempt = 0
        while !Task.isCancelled {
            attempt += 1
            currentEpoch &+= 1
            let epoch = currentEpoch

            framePool.advanceStreamEpoch(to: epoch)
            await decoderCoordinator.reset(streamEpoch: epoch, clearFallback: attempt == 1)

            connectionState = attempt == 1 ? .connecting : .reconnecting(attempt: attempt - 1)

            if password == nil, let passwordProvider {
                password = await passwordProvider(config)
            }

            let resolved = await networkResolver.resolveEndpoint(for: config, probeLANIfNeeded: true)
            resolvedRoute = resolved.route

            guard let streamURL = buildStreamURL(endpoint: resolved.endpoint) else {
                connectionState = .failed("Invalid camera stream URL")
                lastErrorMessage = "Invalid camera stream URL"
                return
            }

            do {
                try await runTransport(url: streamURL, epoch: epoch)
                if Task.isCancelled { return }
            } catch {
                if Task.isCancelled { return }
                lastErrorMessage = error.localizedDescription
            }

            await disconnectCurrentTransport()

            // Exponential backoff capped at 30s
            let backoffSeconds = min(30.0, pow(2.0, Double(min(attempt, 5))))
            connectionState = .reconnecting(attempt: attempt)
            try? await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
        }
    }

    private func runTransport(url: URL, epoch: UInt64) async throws {
        let mode = resolvedProtocol(for: url)
        switch mode {
        case .rtspTCP, .rtspUDP, .rtspMulticast, .auto:
            let rtspMode: RTSPTransportMode
            switch mode {
            case .rtspUDP: rtspMode = .udp
            case .rtspMulticast: rtspMode = .udpMulticast
            default: rtspMode = .tcpInterleaved
            }

            let client = RTSPClient(
                url: url,
                username: config.username,
                password: password,
                authMethod: config.authMethod,
                transportMode: rtspMode,
                tlsPolicy: config.tlsPolicy
            )
            self.rtspClient = client

            let pool = self.framePool
            let acc = self.metricsAccumulator
            let audio = self.audioEngine
            let preRec = self.preRecordingBuffer
            let mdCallback = self.onONVIFMetadata

            await client.setCallbacks(
                onVideoPacket: { packet in
                    acc.recordReceivedPacket(byteCount: packet.data.count)
                    preRec.append(packet)
                    let result = pool.enqueue(packet)
                    if result != .enqueued {
                        acc.recordDroppedFrames(1)
                    }
                },
                onAudioPacket: { audioPacket in
                    audio.ingestAudioPacket(audioPacket)
                },
                onONVIFMetadata: { xmlData, pts in
                    mdCallback?(xmlData, pts)
                },
                onDisconnect: { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.connectionState = .reconnecting(attempt: 1)
                    }
                }
            )

            startConsumerLoop(epoch: epoch)
            _ = try await client.connect(streamEpoch: epoch)
            connectionState = .live
            lastErrorMessage = nil

            // Hold until cancelled or disconnected
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 500_000_000)
                if case .reconnecting = connectionState {
                    break
                }
            }

        case .mjpegPush:
            try await runMJPEGStream(url: url, epoch: epoch)

        case .snapshotJPEG:
            try await runSnapshotPolling(url: url, epoch: epoch)

        case .httpVideo:
            activeTransportError = nil
            metricsAccumulator.setActiveTier(.avPlayerHLS)
            hlsAdapter.setMuted(isAudioMuted)
            configurePlaybackAudioSessionIfNeeded()

            hlsAdapter.onStatusChange = { [weak self] status, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch status {
                    case .readyToPlay:
                        self.connectionState = .live
                        self.lastErrorMessage = nil
                    case .failed:
                        let err = error ?? RTSPClientError.connectionFailed("HLS playback failed")
                        self.lastErrorMessage = err.localizedDescription
                        self.activeTransportError = err
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            }
            hlsAdapter.onTimeControlStatusChange = { [weak self] tcStatus in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if tcStatus == .playing {
                        self.connectionState = .live
                        self.lastErrorMessage = nil
                    }
                }
            }
            hlsAdapter.onPlaybackError = { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastErrorMessage = error.localizedDescription
                    self.activeTransportError = error
                }
            }

            hlsAdapter.load(
                url: url,
                headers: basicAuthHeaders(),
                enableVideoOutput: routingRequirements.requiresCPUPixels
            )

            var lastHLSTick = Date()
            while !Task.isCancelled {
                if let transportError = activeTransportError {
                    throw transportError
                }
                if hlsAdapter.player.currentItem?.status == .failed {
                    let err = hlsAdapter.currentError ?? RTSPClientError.connectionFailed("HLS playback failed")
                    lastErrorMessage = err.localizedDescription
                    throw err
                }

                if routingRequirements.requiresCPUPixels {
                    if let frame = hlsAdapter.copyCurrentFrame(cameraID: config.id, extractLuma: true) {
                        onDecodedFrame?(frame)
                    }
                }

                let now = Date()
                if hlsAdapter.isActivelyPlaying {
                    if connectionState != .live {
                        connectionState = .live
                        lastErrorMessage = nil
                    }
                    metricsAccumulator.recordRenderedFrame(now: now)
                    let kbps = hlsAdapter.estimatedBitrateKbps
                    if kbps > 0 {
                        let dt = min(0.5, max(0.01, now.timeIntervalSince(lastHLSTick)))
                        let approxBytes = max(1, Int((kbps * 1000.0 / 8.0) * dt))
                        metricsAccumulator.recordReceivedPacket(byteCount: approxBytes, now: now)
                    }
                }
                lastHLSTick = now
                try? await Task.sleep(nanoseconds: 33_000_000)
            }

        case .proprietary, .p2p, .cloud:
            throw RTSPClientError.unsupportedTransport("Protocol \(mode.rawValue) requires vendor bridge")
        }
    }

    private func startConsumerLoop(epoch: UInt64) {
        let pool = self.framePool
        let coordinator = self.decoderCoordinator
        let acc = self.metricsAccumulator
        let rec = self.recorder

        let consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                guard let slot = pool.dequeueReadySlot() else {
                    try? await Task.sleep(nanoseconds: 4_000_000)
                    continue
                }
                let packet = slot.toEncodedPacket()
                pool.returnSlot(slot)

                guard packet.streamEpoch == epoch else { continue }

                let decoded = await coordinator.processPacket(packet)
                if decoded {
                    acc.recordRenderedFrame()
                }
                let tier = await coordinator.activeTier
                acc.setActiveTier(tier)

                if let rec, let self, await self.isRecording {
                    try? await rec.appendEncodedVideoPacket(packet)
                }
            }
        }
        tasks.set(consumerTask, forKey: "consumer")
    }

    private func runMJPEGStream(url: URL, epoch: UInt64) async throws {
        let session = TLSPolicySessionDelegate.makeSession(policy: config.tlsPolicy)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        for (k, v) in basicAuthHeaders() {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RTSPClientError.protocolError("Non-HTTP MJPEG response")
        }

        if http.statusCode == 401, let user = config.username {
            let authHeaders = http.allHeaderFields.compactMap { k, v -> String? in
                guard (k as? String)?.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame else { return nil }
                return v as? String
            }
            HTTPDigestAuth.applyAuthorization(
                to: &request,
                authMethod: config.authMethod,
                wwwAuthenticateHeaders: authHeaders,
                username: user,
                password: password ?? ""
            )
            return try await streamMJPEGBytes(session: session, request: request, epoch: epoch)
        }

        guard (200..<300).contains(http.statusCode) else {
            throw RTSPClientError.httpStatusError(statusCode: http.statusCode, reason: "MJPEG HTTP error")
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        var parser = MultipartMJPEGParser(boundary: MultipartMJPEGParser.extractBoundary(fromContentType: contentType))
        connectionState = .live

        var chunk = Data()
        chunk.reserveCapacity(16384)
        for try await byte in bytes {
            if Task.isCancelled { break }
            chunk.append(byte)
            if chunk.count >= 4096 || byte == 0xD9 {
                let frames = parser.append(chunk)
                chunk.removeAll(keepingCapacity: true)
                for jpeg in frames {
                    await ingestJPEGFrame(jpeg, epoch: epoch)
                }
            }
        }
    }

    private func streamMJPEGBytes(session: URLSession, request: URLRequest, epoch: UInt64) async throws {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw RTSPClientError.unauthorized
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        var parser = MultipartMJPEGParser(boundary: MultipartMJPEGParser.extractBoundary(fromContentType: contentType))
        connectionState = .live

        var chunk = Data()
        chunk.reserveCapacity(16384)
        for try await byte in bytes {
            if Task.isCancelled { break }
            chunk.append(byte)
            if chunk.count >= 4096 || byte == 0xD9 {
                let frames = parser.append(chunk)
                chunk.removeAll(keepingCapacity: true)
                for jpeg in frames {
                    await ingestJPEGFrame(jpeg, epoch: epoch)
                }
            }
        }
    }

    private func runSnapshotPolling(url: URL, epoch: UInt64) async throws {
        let session = TLSPolicySessionDelegate.makeSession(policy: config.tlsPolicy)
        defer { session.invalidateAndCancel() }
        connectionState = .live

        while !Task.isCancelled {
            var request = URLRequest(url: url)
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 401, let user = config.username {
                let authHeaders = http.allHeaderFields.compactMap { k, v -> String? in
                    guard (k as? String)?.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame else { return nil }
                    return v as? String
                }
                HTTPDigestAuth.applyAuthorization(
                    to: &request,
                    authMethod: config.authMethod,
                    wwwAuthenticateHeaders: authHeaders,
                    username: user,
                    password: password ?? ""
                )
                let (retryData, _) = try await session.data(for: request)
                await ingestJPEGFrame(retryData, epoch: epoch)
            } else {
                await ingestJPEGFrame(data, epoch: epoch)
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func ingestJPEGFrame(_ jpegData: Data, epoch: UInt64) async {
        guard !jpegData.isEmpty else { return }
        metricsAccumulator.recordReceivedPacket(byteCount: jpegData.count)
        let packet = EncodedMediaPacket(
            streamEpoch: epoch,
            codec: .mjpeg,
            pts: Date().timeIntervalSince1970,
            isKeyFrame: true,
            data: jpegData
        )
        let decoded = await decoderCoordinator.processPacket(packet)
        if decoded {
            metricsAccumulator.recordRenderedFrame()
            metricsAccumulator.setActiveTier(.mjpegSoftware)
        }
    }

    private func runMetricsAndWatchdogLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { break }
            await decoderCoordinator.evaluateWatchdogs()
            metrics = metricsAccumulator.snapshot()
        }
    }

    private func wireCallbacks() async {
        let frameTap = self.onDecodedFrame
        let audioTap = self.onAudioPCMFrame
        let acc = self.metricsAccumulator

        audioEngine.onAudioPCMFrame = { pcm in
            audioTap?(pcm)
        }

        await decoderCoordinator.setCallbacks(
            onDecodedFrame: { [weak self] frame in
                frameTap?(frame)
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isRecording, let rec = self.recorder, self.routingRequirements.burnTimestampEnabled {
                        try? await rec.appendPixelBufferFrame(frame)
                    }
                }
            },
            onMJPEGImage: { [weak self] cgImage, _ in
                Task { @MainActor [weak self] in
                    self?.latestSnapshotCGImage = cgImage
                }
            },
            onTierChanged: { newTier in
                acc.setActiveTier(newTier)
            },
            onStallRecoveryNeeded: { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reconnect()
                }
            }
        )

        if let recorder {
            await recorder.setOnSegmentCompleted { [weak self] segment in
                Task { @MainActor [weak self] in
                    await self?.handleCompletedSegment(segment)
                }
            }
        }
    }

    private func handleCompletedSegment(_ segment: RecordedSegmentInfo) async {
        if let quotaManager {
            let dir = segment.fileURL.deletingLastPathComponent()
            _ = try? await quotaManager.enforceQuota(
                in: dir,
                quotaMB: appSettings.localQuotaMB,
                allowedExtensions: ["mp4", "mov"]
            )
        }
        let remoteDestinations = config.recording.destinations.subtracting(.local)
        if let uploadManager, !remoteDestinations.isEmpty {
            _ = await uploadManager.enqueue(
                fileURL: segment.fileURL,
                cameraID: config.id,
                destinations: remoteDestinations,
                deleteTempFileWhenDone: !config.recording.destinations.contains(.local)
            )
        }
    }

    private func disconnectCurrentTransport() async {
        if let rtspClient {
            await rtspClient.disconnect(sendTeardown: true)
            self.rtspClient = nil
        }
        hlsAdapter.onStatusChange = nil
        hlsAdapter.onTimeControlStatusChange = nil
        hlsAdapter.onPlaybackError = nil
        hlsAdapter.stop()
        activeTransportError = nil
        tasks.set(nil, forKey: "consumer")
    }

    // MARK: - Helpers

    public static func resolveEffectiveProfile(
        requested: StreamProfile,
        hasSubStream: Bool,
        gridTileCount: Int,
        zoomScale: CGFloat
    ) -> StreamProfile {
        switch requested {
        case .main:
            return .main
        case .sub:
            return hasSubStream ? .sub : .main
        case .auto:
            guard hasSubStream else { return .main }
            if gridTileCount >= 4 && zoomScale < 2.0 {
                return .sub
            }
            return .main
        }
    }

    internal func buildStreamURL(endpoint: NetworkEndpoint) -> URL? {
        Self.buildStreamURL(
            config: config,
            endpoint: endpoint,
            activeStreamProfile: activeStreamProfile
        )
    }

    public static func buildStreamURL(
        config: CameraConfig,
        endpoint: NetworkEndpoint,
        activeStreamProfile: StreamProfile = .main
    ) -> URL? {
        let rawPath: String
        switch config.protocolMode {
        case .snapshotJPEG:
            rawPath = config.snapshotPath ?? config.mainStreamPath
        default:
            if activeStreamProfile == .sub, let sub = config.subStreamPath, !sub.isEmpty {
                rawPath = sub
            } else {
                rawPath = config.mainStreamPath
            }
        }

        if rawPath.lowercased().contains("://") {
            return URL(string: rawPath)
        }

        let effectivePath = rawPath.isEmpty ? endpoint.path : rawPath
        let scheme: String
        switch config.protocolMode {
        case .mjpegPush, .snapshotJPEG, .httpVideo:
            scheme = endpoint.useTLS ? "https" : "http"
        case .rtspTCP, .rtspUDP, .rtspMulticast:
            scheme = endpoint.useTLS ? "rtsps" : "rtsp"
        case .auto, .proprietary, .p2p, .cloud:
            let lowerPath = effectivePath.lowercased()
            if lowerPath.hasSuffix(".m3u8") || lowerPath.hasSuffix(".mpd") || lowerPath.hasSuffix(".jpg") || lowerPath.hasSuffix(".mjpg") {
                scheme = endpoint.useTLS ? "https" : "http"
            } else {
                scheme = endpoint.useTLS ? "rtsps" : "rtsp"
            }
        }

        let normalizedPath: String
        if effectivePath.isEmpty || effectivePath.hasPrefix("/") {
            normalizedPath = effectivePath
        } else {
            normalizedPath = "/\(effectivePath)"
        }
        let formattedHost = endpoint.host.contains(":") && !endpoint.host.hasPrefix("[")
            ? "[\(endpoint.host)]"
            : endpoint.host
        let omitPort = (scheme == "https" && endpoint.port == 443) || (scheme == "http" && endpoint.port == 80)
        let portSegment = omitPort ? "" : ":\(endpoint.port)"
        return URL(string: "\(scheme)://\(formattedHost)\(portSegment)\(normalizedPath)")
    }

    private func resolvedProtocol(for url: URL) -> CameraProtocol {
        if config.protocolMode != .auto {
            return config.protocolMode
        }
        let lower = url.absoluteString.lowercased()
        if lower.hasSuffix(".m3u8") || lower.hasSuffix(".mpd") {
            return .httpVideo
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return .mjpegPush
        }
        return .rtspTCP
    }

    private func basicAuthHeaders() -> [String: String] {
        guard config.authMethod == .basic,
              let user = config.username, !user.isEmpty else {
            return [:]
        }
        return ["Authorization": HTTPBasicAuth.authorizationHeader(username: user, password: password ?? "")]
    }
}
