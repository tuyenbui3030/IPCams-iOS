import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import IPCamsAnalytics
import IPCamsCore
import IPCamsMedia
import IPCamsNetwork
import Observation
import os

/// Coordinates live `CameraSessionController` instances, stream-profile switching,
/// and per-camera `AnalyticsPipeline` event persistence across Grid, Fullscreen, and PiP.
@MainActor
@Observable
public final class CameraSessionManager {
    public private(set) var controllers: [UUID: CameraSessionController] = [:]
    public private(set) var activePiPCameraID: UUID?
    public private(set) var fullscreenCameraID: UUID?
    public private(set) var gridTileCountByCamera: [UUID: Int] = [:]
    public private(set) var latestAudioDecibelsByCamera: [UUID: Float] = [:]

    private let database: IPCamsDatabase
    private let networkResolver: HomeAwayNetworkResolver
    private let alertDispatcher: AlertDispatcher
    private let quotaManager: StorageQuotaManager
    private let uploadManager: FanOutUploadManager
    private let passwordProvider: @Sendable (CameraConfig) async -> String?
    private let onEventEmitted: @MainActor @Sendable (CameraEvent) -> Void

    private var appSettings: AppSettings
    private var analyticsPipelines: [UUID: AnalyticsPipeline] = [:]
    private var analyticsTasks: [UUID: Task<Void, Never>] = [:]
    private let frameGate = AnalyticsFrameGate()

    public init(
        database: IPCamsDatabase,
        networkResolver: HomeAwayNetworkResolver,
        alertDispatcher: AlertDispatcher,
        quotaManager: StorageQuotaManager,
        uploadManager: FanOutUploadManager,
        appSettings: AppSettings = .default,
        passwordProvider: @escaping @Sendable (CameraConfig) async -> String?,
        onEventEmitted: @escaping @MainActor @Sendable (CameraEvent) -> Void
    ) {
        self.database = database
        self.networkResolver = networkResolver
        self.alertDispatcher = alertDispatcher
        self.quotaManager = quotaManager
        self.uploadManager = uploadManager
        self.appSettings = appSettings
        self.passwordProvider = passwordProvider
        self.onEventEmitted = onEventEmitted
    }

    public var liveCameraCount: Int {
        controllers.values.filter { $0.connectionState == .live }.count
    }

    public var activeStreamCount: Int {
        liveCameraCount
    }

    public func controller(for cameraID: UUID) -> CameraSessionController? {
        controllers[cameraID]
    }

    public func existingController(for cameraID: UUID) -> CameraSessionController? {
        controllers[cameraID]
    }

    public func metricsSnapshot() -> [UUID: StreamMetrics] {
        controllers.mapValues(\.metrics)
    }

    /// Returns an existing `CameraSessionController` or creates and wires one for `camera`.
    public func controller(for camera: CameraConfig) -> CameraSessionController {
        if let existing = controllers[camera.id] {
            return existing
        }

        let recordingsDir = Self.recordingsDirectory(for: camera.id)
        let controller = CameraSessionController(
            config: camera,
            appSettings: appSettings,
            networkResolver: networkResolver,
            recordingsDirectory: recordingsDir,
            quotaManager: quotaManager,
            uploadManager: uploadManager,
            passwordProvider: passwordProvider
        )

        let cameraID = camera.id
        let gate = frameGate
        controller.onDecodedFrame = { [weak self] frame in
            Task { @MainActor [weak self] in
                if let pixelBuffer = frame.pixelBuffer {
                    self?.enqueuePixelBufferForDisplayIfNeeded(pixelBuffer, pts: frame.timestamp, cameraID: cameraID)
                }
            }
            guard gate.tryBeginVideoProcessing(for: cameraID) else { return }
            Task { @MainActor [weak self] in
                defer { gate.endVideoProcessing(for: cameraID) }
                await self?.processDecodedVideoFrame(frame, for: cameraID)
            }
        }

        controller.onAudioPCMFrame = { [weak self] pcmFrame in
            let db = pcmFrame.decibels
            Task { @MainActor [weak self] in
                self?.latestAudioDecibelsByCamera[cameraID] = db
            }
            guard gate.tryBeginAudioProcessing(for: cameraID) else { return }
            Task { @MainActor [weak self] in
                defer { gate.endAudioProcessing(for: cameraID) }
                await self?.processAudioPCMFrame(pcmFrame, for: cameraID)
            }
        }

        controllers[camera.id] = controller
        configureAnalyticsPipelineIfNeeded(for: camera)
        return controller
    }

    /// Starts streaming for `camera` if enabled, applying the appropriate grid/fullscreen stream profile.
    public func startSession(for camera: CameraConfig, gridTileCount: Int = 1) {
        guard camera.isEnabled else { return }
        let session = controller(for: camera)
        gridTileCountByCamera[camera.id] = max(1, gridTileCount)
        applyEffectiveViewport(for: camera.id, gridTileCount: gridTileCount, zoomScale: 1.0)
        session.start()
    }

    public func startSession(for camera: CameraConfig, isFullscreen: Bool) async {
        if isFullscreen {
            fullscreenCameraID = camera.id
            startSession(for: camera, gridTileCount: 1)
        } else {
            if fullscreenCameraID == camera.id {
                fullscreenCameraID = nil
            }
            let tiles = gridTileCountByCamera[camera.id] ?? 4
            startSession(for: camera, gridTileCount: tiles)
        }
    }

    public func stopAll() async {
        let allIDs = Array(controllers.keys)
        for cameraID in allIDs {
            await stopSession(for: cameraID)
        }
    }

    public func stopSession(for cameraID: UUID) async {
        if let controller = controllers[cameraID] {
            await controller.stop()
        }
        teardownAnalyticsPipeline(for: cameraID)
        controllers.removeValue(forKey: cameraID)
        gridTileCountByCamera.removeValue(forKey: cameraID)
        latestAudioDecibelsByCamera.removeValue(forKey: cameraID)
        if activePiPCameraID == cameraID {
            activePiPCameraID = nil
        }
        if fullscreenCameraID == cameraID {
            fullscreenCameraID = nil
        }
    }

    /// Stops controllers not in `activeCameraIDs`, preserving any active PiP or fullscreen camera.
    public func stopAllUnused(activeCameraIDs: Set<UUID>) async {
        var keep = activeCameraIDs
        if let pipID = activePiPCameraID {
            keep.insert(pipID)
        }
        if let fsID = fullscreenCameraID {
            keep.insert(fsID)
        }

        let toStop = controllers.keys.filter { !keep.contains($0) }
        for cameraID in toStop {
            await stopSession(for: cameraID)
        }
    }

    /// Synchronizes active controllers and analytics pipelines with updated camera configs & settings.
    public func sync(cameras: [CameraConfig], settings: AppSettings) async {
        self.appSettings = settings
        let byID = Dictionary(uniqueKeysWithValues: cameras.map { ($0.id, $0) })

        let removedIDs = controllers.keys.filter { byID[$0] == nil }
        for id in removedIDs {
            await stopSession(for: id)
        }

        for camera in cameras {
            guard let existing = controllers[camera.id] else { continue }
            await existing.updateAppSettings(settings)
            await existing.updateConfig(camera)
            if !camera.isEnabled {
                await stopSession(for: camera.id)
            } else {
                configureAnalyticsPipelineIfNeeded(for: camera)
            }
        }
    }

    public func updateAppSettings(_ settings: AppSettings) async {
        self.appSettings = settings
        for controller in controllers.values {
            await controller.updateAppSettings(settings)
        }
    }

    /// Updates grid tile count for visible cameras so `StreamProfile.auto` switches between Sub and Main.
    public func setGridTileCount(_ tileCount: Int, for cameraIDs: [UUID]) {
        let safeCount = max(1, tileCount)
        for id in cameraIDs {
            gridTileCountByCamera[id] = safeCount
            if fullscreenCameraID != id {
                applyEffectiveViewport(for: id, gridTileCount: safeCount, zoomScale: 1.0)
            }
        }
    }

    public func enterFullscreen(cameraID: UUID) {
        fullscreenCameraID = cameraID
        applyEffectiveViewport(for: cameraID, gridTileCount: 1, zoomScale: 1.0)
    }

    public func exitFullscreen(cameraID: UUID, restoreGridTileCount: Int? = nil) {
        if fullscreenCameraID == cameraID {
            fullscreenCameraID = nil
        }
        let targetTiles = restoreGridTileCount ?? gridTileCountByCamera[cameraID] ?? 1
        applyEffectiveViewport(for: cameraID, gridTileCount: targetTiles, zoomScale: 1.0)
    }

    public func updateZoomScale(_ zoomScale: CGFloat, for cameraID: UUID) {
        let tiles = fullscreenCameraID == cameraID ? 1 : (gridTileCountByCamera[cameraID] ?? 1)
        applyEffectiveViewport(for: cameraID, gridTileCount: tiles, zoomScale: zoomScale)
    }

    public func setPiPActive(_ active: Bool, for cameraID: UUID) {
        if active {
            activePiPCameraID = cameraID
        } else if activePiPCameraID == cameraID {
            activePiPCameraID = nil
        }
        controllers[cameraID]?.setPiPActive(active)
    }

    // MARK: - Viewport & Profile Switching

    private func applyEffectiveViewport(for cameraID: UUID, gridTileCount: Int, zoomScale: CGFloat) {
        guard let controller = controllers[cameraID] else { return }
        // In multi-camera grids (>= 2 tiles), map to >= 4 so CameraSessionController's
        // StreamProfile.auto picks Sub stream in grid and Main stream in fullscreen single view.
        let effectiveTileCount = gridTileCount > 1 ? max(4, gridTileCount) : 1
        controller.updateViewport(gridTileCount: effectiveTileCount, zoomScale: zoomScale)
    }

    // MARK: - Analytics Wiring & Event Persistence

    private func configureAnalyticsPipelineIfNeeded(for camera: CameraConfig) {
        let needsAnalytics = camera.motion.enabled || camera.ai.enabled || camera.audioEnabled
        guard needsAnalytics else {
            teardownAnalyticsPipeline(for: camera.id)
            return
        }

        let audioConfig = AudioAlarmConfiguration(enabled: camera.audioEnabled)

        if let existingPipeline = analyticsPipelines[camera.id] {
            Task {
                await existingPipeline.updateCamera(camera)
                await existingPipeline.updateAudioConfiguration(audioConfig)
            }
            return
        }

        let pipeline = AnalyticsPipeline(
            camera: camera,
            audioConfiguration: audioConfig,
            alertDispatcher: alertDispatcher
        )
        analyticsPipelines[camera.id] = pipeline

        let eventStream = pipeline.events
        let db = database
        let emitCallback = onEventEmitted
        analyticsTasks[camera.id] = Task { @MainActor [weak self] in
            for await event in eventStream {
                guard !Task.isCancelled, self != nil else { break }
                try? await db.addEvent(event)
                emitCallback(event)
            }
        }
    }

    private func teardownAnalyticsPipeline(for cameraID: UUID) {
        analyticsTasks[cameraID]?.cancel()
        analyticsTasks.removeValue(forKey: cameraID)
        if let pipeline = analyticsPipelines.removeValue(forKey: cameraID) {
            Task {
                await pipeline.finish()
            }
        }
    }

    private func processDecodedVideoFrame(_ frame: DecodedVideoFrame, for cameraID: UUID) async {
        guard let pipeline = analyticsPipelines[cameraID] else { return }
        let config = controllers[cameraID]?.config
        guard config?.motion.enabled == true || config?.ai.enabled == true else { return }
        _ = try? await pipeline.processVideoFrame(frame)
    }

    private func enqueuePixelBufferForDisplayIfNeeded(
        _ pixelBuffer: CVPixelBuffer,
        pts: TimeInterval,
        cameraID: UUID
    ) {
        guard let controller = controllers[cameraID],
              controller.metrics.activeDecoderTier == .videoToolboxPixelBuffer else {
            return
        }
        let renderer = controller.directRenderer.displayLayer.sampleBufferRenderer
        guard renderer.isReadyForMoreMediaData else { return }

        var formatDesc: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard descStatus == noErr, let formatDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 90_000),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let rawDict = CFArrayGetValueAtIndex(attachments, 0) {
            let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        renderer.enqueue(sampleBuffer)
    }

    private func processAudioPCMFrame(_ frame: AudioPCMFrame, for cameraID: UUID) async {
        guard let pipeline = analyticsPipelines[cameraID] else { return }
        guard controllers[cameraID]?.config.audioEnabled == true else { return }
        _ = await pipeline.processAudioFrame(frame)
    }

    private static func recordingsDirectory(for cameraID: UUID) -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport
            .appendingPathComponent("IPCams", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
            .appendingPathComponent(cameraID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// Lock-protected per-camera concurrency gate preventing overlapping analytics tasks on 30fps streams.
private final class AnalyticsFrameGate: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var busyVideo: Set<UUID> = []
    private var busyAudio: Set<UUID> = []

    func tryBeginVideoProcessing(for cameraID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return busyVideo.insert(cameraID).inserted
    }

    func endVideoProcessing(for cameraID: UUID) {
        lock.lock()
        busyVideo.remove(cameraID)
        lock.unlock()
    }

    func tryBeginAudioProcessing(for cameraID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return busyAudio.insert(cameraID).inserted
    }

    func endAudioProcessing(for cameraID: UUID) {
        lock.lock()
        busyAudio.remove(cameraID)
        lock.unlock()
    }
}
