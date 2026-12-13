import CoreGraphics
import Foundation
import IPCamsCore
import os

/// Policy inputs controlling how `ThreeTierDecoderCoordinator` chooses between Tier 1, Tier 2, and Tier 3.
public struct DecoderRoutingRequirements: Sendable, Equatable {
    public var preference: DecoderPreference
    public var motionDetectionEnabled: Bool
    public var aiDetectionEnabled: Bool
    public var burnTimestampEnabled: Bool
    public var snapshotRequested: Bool

    public var requiresCPUPixels: Bool {
        motionDetectionEnabled || aiDetectionEnabled || burnTimestampEnabled || snapshotRequested
    }

    public init(
        preference: DecoderPreference = .autoThreeTier,
        motionDetectionEnabled: Bool = false,
        aiDetectionEnabled: Bool = false,
        burnTimestampEnabled: Bool = false,
        snapshotRequested: Bool = false
    ) {
        self.preference = preference
        self.motionDetectionEnabled = motionDetectionEnabled
        self.aiDetectionEnabled = aiDetectionEnabled
        self.burnTimestampEnabled = burnTimestampEnabled
        self.snapshotRequested = snapshotRequested
    }
}

/// Coordinates Tier 1 (`DirectSampleBufferRenderer`), Tier 2 (`VideoToolboxDecoder`),
/// and Tier 3 (`MJPEGDecoder`, `HLSStreamAdapter`, optional `SoftwareDecoderBridge`).
///
/// Includes:
/// - Automatic Tier 1 vs Tier 2 routing based on CPU pixel access requirements
/// - 8-second Hardware-to-Software fallback watchdog (when packets arrive for 8s with 0 decoded frames)
/// - 30-second stall recovery watchdog (triggers codec/session restart)
public actor ThreeTierDecoderCoordinator {
    public let cameraID: UUID
    public let hardwareWatchdogSeconds: TimeInterval
    public let stallRecoverySeconds: TimeInterval

    private let directRenderer: DirectSampleBufferRenderer?
    private let videoToolboxDecoder: VideoToolboxDecoder
    private let mjpegDecoder: MJPEGDecoder
    private let softwareBridge: SoftwareDecoderBridge?

    private var requirements: DecoderRoutingRequirements
    public private(set) var activeTier: DecoderTier
    private var forcedSoftwareFallback = false

    // Watchdog tracking
    private var firstUnansweredPacketAt: Date?
    private var lastPacketAt: Date?
    private var lastDecodedFrameAt: Date?
    private var decodedFramesSinceTierStart: Int = 0
    private var softwareBridgeOpenedCodec: VideoCodecType?

    // Callbacks
    private var decodedFrameHandler: (@Sendable (DecodedVideoFrame) -> Void)?
    private var mjpegImageHandler: (@Sendable (CGImage, DecodedVideoFrame) -> Void)?
    private var tierChangedHandler: (@Sendable (DecoderTier) -> Void)?
    private var stallRecoveryHandler: (@Sendable (String) -> Void)?

    public init(
        cameraID: UUID,
        directRenderer: DirectSampleBufferRenderer? = nil,
        videoToolboxDecoder: VideoToolboxDecoder? = nil,
        mjpegDecoder: MJPEGDecoder? = nil,
        softwareBridge: SoftwareDecoderBridge? = nil,
        requirements: DecoderRoutingRequirements = DecoderRoutingRequirements(),
        hardwareWatchdogSeconds: TimeInterval = 8.0,
        stallRecoverySeconds: TimeInterval = 30.0
    ) {
        self.cameraID = cameraID
        self.directRenderer = directRenderer
        self.videoToolboxDecoder = videoToolboxDecoder ?? VideoToolboxDecoder(cameraID: cameraID)
        self.mjpegDecoder = mjpegDecoder ?? MJPEGDecoder(cameraID: cameraID)
        self.softwareBridge = softwareBridge
        self.requirements = requirements
        self.hardwareWatchdogSeconds = max(1.0, hardwareWatchdogSeconds)
        self.stallRecoverySeconds = max(5.0, stallRecoverySeconds)
        self.activeTier = Self.selectTier(for: .h264, requirements: requirements, forcedFallback: false, hasSoftwareBridge: softwareBridge != nil)
    }

    public func setCallbacks(
        onDecodedFrame: (@Sendable (DecodedVideoFrame) -> Void)? = nil,
        onMJPEGImage: (@Sendable (CGImage, DecodedVideoFrame) -> Void)? = nil,
        onTierChanged: (@Sendable (DecoderTier) -> Void)? = nil,
        onStallRecoveryNeeded: (@Sendable (String) -> Void)? = nil
    ) {
        self.decodedFrameHandler = onDecodedFrame
        self.mjpegImageHandler = onMJPEGImage
        self.tierChangedHandler = onTierChanged
        self.stallRecoveryHandler = onStallRecoveryNeeded
    }

    public func updateRequirements(_ newRequirements: DecoderRoutingRequirements) {
        self.requirements = newRequirements
    }

    public func reset(streamEpoch: UInt64? = nil, clearFallback: Bool = false) async {
        if clearFallback {
            forcedSoftwareFallback = false
        }
        firstUnansweredPacketAt = nil
        lastPacketAt = nil
        lastDecodedFrameAt = nil
        decodedFramesSinceTierStart = 0
        softwareBridgeOpenedCodec = nil

        videoToolboxDecoder.reset(streamEpoch: streamEpoch)
        mjpegDecoder.reset()
        await softwareBridge?.reset()
        if let directRenderer {
            await MainActor.run {
                directRenderer.reset(streamEpoch: streamEpoch)
            }
        }
    }

    /// Processes an incoming `EncodedMediaPacket` through the selected decoding tier.
    /// Returns `true` if a frame was rendered/decoded.
    @discardableResult
    public func processPacket(_ packet: EncodedMediaPacket, now: Date = Date()) async -> Bool {
        lastPacketAt = now

        let targetTier = Self.selectTier(
            for: packet.codec,
            requirements: requirements,
            forcedFallback: forcedSoftwareFallback,
            hasSoftwareBridge: softwareBridge != nil
        )

        if targetTier != activeTier {
            activeTier = targetTier
            decodedFramesSinceTierStart = 0
            firstUnansweredPacketAt = now
            tierChangedHandler?(targetTier)
        } else if decodedFramesSinceTierStart == 0 && firstUnansweredPacketAt == nil {
            firstUnansweredPacketAt = now
        }

        // 8-second Hardware-to-Software watchdog check
        if !forcedSoftwareFallback,
           (activeTier == .directSurface || activeTier == .videoToolboxPixelBuffer),
           decodedFramesSinceTierStart == 0,
           let startAt = firstUnansweredPacketAt,
           now.timeIntervalSince(startAt) >= hardwareWatchdogSeconds {
            if softwareBridge != nil {
                forcedSoftwareFallback = true
                activeTier = .softwareBridge
                decodedFramesSinceTierStart = 0
                firstUnansweredPacketAt = now
                tierChangedHandler?(.softwareBridge)
            } else {
                // No SW bridge installed: reset HW session and wait for IDR before escalating to stall recovery.
                await reset(streamEpoch: packet.streamEpoch, clearFallback: false)
                firstUnansweredPacketAt = now
            }
        }

        var producedFrame = false

        switch activeTier {
        case .directSurface:
            if let directRenderer {
                let enqueued = await MainActor.run {
                    directRenderer.render(packet)
                }
                if enqueued {
                    markFrameDecoded(at: now)
                    producedFrame = true
                }
            } else {
                // Fallback to Tier 2 if no AVSampleBufferDisplayLayer was attached (e.g. headless unit test).
                if let frame = videoToolboxDecoder.decode(packet) {
                    markFrameDecoded(at: now)
                    decodedFrameHandler?(frame)
                    producedFrame = true
                }
            }

        case .videoToolboxPixelBuffer:
            if let frame = videoToolboxDecoder.decode(packet) {
                markFrameDecoded(at: now)
                decodedFrameHandler?(frame)
                producedFrame = true
            }

        case .mjpegSoftware:
            if let result = mjpegDecoder.decodeJPEG(packet.data, timestamp: packet.pts) {
                markFrameDecoded(at: now)
                decodedFrameHandler?(result.frame)
                mjpegImageHandler?(result.cgImage, result.frame)
                producedFrame = true
            }

        case .softwareBridge:
            if let bridge = softwareBridge {
                do {
                    if softwareBridgeOpenedCodec != packet.codec {
                        let extradata = combineExtradata(vps: packet.vps, sps: packet.sps, pps: packet.pps)
                        try await bridge.open(
                            codec: packet.codec,
                            extradata: extradata,
                            width: packet.width,
                            height: packet.height
                        )
                        softwareBridgeOpenedCodec = packet.codec
                    }
                    if let frame = try await bridge.decode(packet: packet, cameraID: cameraID) {
                        markFrameDecoded(at: now)
                        decodedFrameHandler?(frame)
                        producedFrame = true
                    }
                } catch {
                    softwareBridgeOpenedCodec = nil
                }
            }

        case .avPlayerHLS:
            // Managed externally by HLSStreamAdapter.
            break
        }

        // 30-second stall watchdog evaluation
        evaluateStallWatchdog(at: now)
        return producedFrame
    }

    /// Evaluates the 8s HW->SW fallback and 30s stall watchdogs even during network silence.
    public func evaluateWatchdogs(at now: Date = Date()) async {
        if !forcedSoftwareFallback,
           (activeTier == .directSurface || activeTier == .videoToolboxPixelBuffer),
           decodedFramesSinceTierStart == 0,
           let startAt = firstUnansweredPacketAt,
           now.timeIntervalSince(startAt) >= hardwareWatchdogSeconds,
           softwareBridge != nil {
            forcedSoftwareFallback = true
            activeTier = .softwareBridge
            decodedFramesSinceTierStart = 0
            firstUnansweredPacketAt = now
            tierChangedHandler?(.softwareBridge)
        }

        evaluateStallWatchdog(at: now)
    }

    // MARK: - Tier Selection

    public static func selectTier(
        for codec: VideoCodecType,
        requirements: DecoderRoutingRequirements,
        forcedFallback: Bool,
        hasSoftwareBridge: Bool
    ) -> DecoderTier {
        if codec == .mjpeg {
            return .mjpegSoftware
        }
        if (forcedFallback || requirements.preference == .softwareFallback) && hasSoftwareBridge {
            return .softwareBridge
        }
        switch requirements.preference {
        case .directSurfaceOnly:
            return .directSurface
        case .videoToolboxBitmap:
            return .videoToolboxPixelBuffer
        case .softwareFallback:
            return hasSoftwareBridge ? .softwareBridge : .videoToolboxPixelBuffer
        case .autoThreeTier:
            if codec == .av1 && hasSoftwareBridge {
                return .softwareBridge
            }
            return requirements.requiresCPUPixels ? .videoToolboxPixelBuffer : .directSurface
        }
    }

    // MARK: - Private

    private func markFrameDecoded(at date: Date) {
        decodedFramesSinceTierStart += 1
        lastDecodedFrameAt = date
        firstUnansweredPacketAt = nil
    }

    private func evaluateStallWatchdog(at now: Date) {
        let reference = lastDecodedFrameAt ?? firstUnansweredPacketAt ?? lastPacketAt
        guard let reference else { return }
        if now.timeIntervalSince(reference) >= stallRecoverySeconds {
            // Reset anchor so we don't fire continuously every packet.
            lastDecodedFrameAt = now
            firstUnansweredPacketAt = now
            stallRecoveryHandler?("No decoded frames for \(Int(stallRecoverySeconds))s")
        }
    }

    private func combineExtradata(vps: Data?, sps: Data?, pps: Data?) -> Data? {
        let startCode = Data([0x00, 0x00, 0x00, 0x01])
        var out = Data()
        for item in [vps, sps, pps].compactMap({ $0 }) where !item.isEmpty {
            out.append(startCode)
            out.append(NALFormatConverter.strippingStartCode(item))
        }
        return out.isEmpty ? nil : out
    }
}
