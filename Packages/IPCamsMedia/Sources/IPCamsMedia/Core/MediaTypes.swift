import CoreVideo
import Foundation

/// Supported video codecs for IP camera streams.
public enum VideoCodecType: String, Codable, Sendable, CaseIterable, Hashable {
    case h264
    case h265
    case av1
    case mjpeg
    case unknown
}

/// Supported audio codecs for IP camera streams and 2-way audio.
public enum AudioCodecType: String, Codable, Sendable, CaseIterable, Hashable {
    case aac
    case opus
    case g711uLaw
    case g711aLaw
    case pcm
    case unknown
}

/// Active decoding tier selected by the three-tier coordinator.
public enum DecoderTier: String, Codable, Sendable, CaseIterable, Hashable {
    case directSurface
    case videoToolboxPixelBuffer
    case mjpegSoftware
    case avPlayerHLS
    case softwareBridge
}

/// Compressed video access unit or frame emitted by network transports (RTSP/MJPEG/HTTP).
public struct EncodedMediaPacket: Sendable, Equatable {
    public let streamEpoch: UInt64
    public let codec: VideoCodecType
    public let pts: TimeInterval
    public let dts: TimeInterval?
    public let isKeyFrame: Bool
    public let data: Data
    public let vps: Data?
    public let sps: Data?
    public let pps: Data?
    public let width: Int?
    public let height: Int?

    public init(
        streamEpoch: UInt64,
        codec: VideoCodecType,
        pts: TimeInterval,
        dts: TimeInterval? = nil,
        isKeyFrame: Bool,
        data: Data,
        vps: Data? = nil,
        sps: Data? = nil,
        pps: Data? = nil,
        width: Int? = nil,
        height: Int? = nil
    ) {
        self.streamEpoch = streamEpoch
        self.codec = codec
        self.pts = pts
        self.dts = dts
        self.isKeyFrame = isKeyFrame
        self.data = data
        self.vps = vps
        self.sps = sps
        self.pps = pps
        self.width = width
        self.height = height
    }
}

/// Compressed audio packet emitted by network transports before decoding.
public struct EncodedAudioPacket: Sendable, Equatable {
    public let streamEpoch: UInt64
    public let codec: AudioCodecType
    public let pts: TimeInterval
    public let sampleRate: Double
    public let channelCount: Int
    public let data: Data
    public let configData: Data?

    public init(
        streamEpoch: UInt64,
        codec: AudioCodecType,
        pts: TimeInterval,
        sampleRate: Double,
        channelCount: Int,
        data: Data,
        configData: Data? = nil
    ) {
        self.streamEpoch = streamEpoch
        self.codec = codec
        self.pts = pts
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.data = data
        self.configData = configData
    }
}

/// Decoded video frame shared between `IPCamsMedia` and `IPCamsAnalytics`.
///
/// Locked shared contract with `IPCamsAnalytics`.
public struct DecodedVideoFrame: @unchecked Sendable {
    public let cameraID: UUID
    public let timestamp: TimeInterval
    public let receivedAt: Date
    public let width: Int
    public let height: Int
    public let pixelBuffer: CVPixelBuffer?
    public let lumaPlane: Data?
    public let lumaStride: Int

    public init(
        cameraID: UUID,
        timestamp: TimeInterval,
        receivedAt: Date = Date(),
        width: Int,
        height: Int,
        pixelBuffer: CVPixelBuffer? = nil,
        lumaPlane: Data? = nil,
        lumaStride: Int = 0
    ) {
        self.cameraID = cameraID
        self.timestamp = timestamp
        self.receivedAt = receivedAt
        self.width = width
        self.height = height
        self.pixelBuffer = pixelBuffer
        self.lumaPlane = lumaPlane
        self.lumaStride = lumaStride
    }
}

/// Decoded linear PCM float frame shared with `IPCamsAnalytics` and UI audio level meters.
public struct AudioPCMFrame: Sendable, Equatable {
    public let cameraID: UUID
    public let timestamp: TimeInterval
    public let sampleRate: Double
    public let channelCount: Int
    public let samples: [Float]
    public let rmsLevel: Float
    public let decibels: Float

    public init(
        cameraID: UUID,
        timestamp: TimeInterval,
        sampleRate: Double,
        channelCount: Int,
        samples: [Float]
    ) {
        self.cameraID = cameraID
        self.timestamp = timestamp
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.samples = samples

        if samples.isEmpty {
            self.rmsLevel = 0
            self.decibels = -96.0
        } else {
            var sumSquares: Double = 0
            for sample in samples {
                let value = Double(sample)
                sumSquares += value * value
            }
            let rms = Float(sqrt(sumSquares / Double(samples.count)))
            self.rmsLevel = rms
            if rms > 1e-6 {
                self.decibels = max(-96.0, 20.0 * log10f(rms))
            } else {
                self.decibels = -96.0
            }
        }
    }
}

/// Live stream telemetry for UI badges, diagnostics, and adaptive throttling.
public struct StreamMetrics: Sendable, Equatable {
    public let fpsReceived: Double
    public let fpsRendered: Double
    public let droppedFrames: Int
    public let bitrateKbps: Double
    public let activeDecoderTier: DecoderTier
    public let lastFrameAt: Date?

    /// Returns `true` when the last decoded/received frame arrived within 3.0 seconds.
    public var isFresh: Bool {
        isFresh(at: Date())
    }

    public func isFresh(at referenceDate: Date, thresholdSeconds: TimeInterval = 3.0) -> Bool {
        guard let lastFrameAt else { return false }
        let elapsed = referenceDate.timeIntervalSince(lastFrameAt)
        return elapsed >= -0.5 && elapsed <= thresholdSeconds
    }

    public init(
        fpsReceived: Double = 0,
        fpsRendered: Double = 0,
        droppedFrames: Int = 0,
        bitrateKbps: Double = 0,
        activeDecoderTier: DecoderTier = .directSurface,
        lastFrameAt: Date? = nil
    ) {
        self.fpsReceived = fpsReceived
        self.fpsRendered = fpsRendered
        self.droppedFrames = droppedFrames
        self.bitrateKbps = bitrateKbps
        self.activeDecoderTier = activeDecoderTier
        self.lastFrameAt = lastFrameAt
    }
}

/// Connection lifecycle state for a camera session.
public enum ConnectionState: Sendable, Equatable {
    case idle
    case connecting
    case live
    case reconnecting(attempt: Int)
    case failed(String)
}
