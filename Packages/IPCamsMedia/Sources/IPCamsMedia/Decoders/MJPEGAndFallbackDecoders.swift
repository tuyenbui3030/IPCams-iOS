import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
#if canImport(QuartzCore)
import QuartzCore
#endif
import os

/// Stateful parser for HTTP `multipart/x-mixed-replace` MJPEG byte streams and raw JPEG SOI/EOI streams.
public struct MultipartMJPEGParser: Sendable {
    private static let jpegSOI = Data([0xFF, 0xD8])
    private static let jpegEOI = Data([0xFF, 0xD9])

    private var buffer = Data()
    private let boundaryData: Data?

    public init(boundary: String? = nil) {
        if let boundary, !boundary.isEmpty {
            let normalized = boundary.hasPrefix("--") ? boundary : "--\(boundary)"
            self.boundaryData = Data(normalized.utf8)
        } else {
            self.boundaryData = nil
        }
    }

    public static func extractBoundary(fromContentType contentType: String?) -> String? {
        guard let contentType else { return nil }
        for part in contentType.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var val = String(trimmed.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines)
                if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                return val.isEmpty ? nil : val
            }
        }
        return nil
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    /// Appends a network chunk and returns any complete JPEG frame payloads extracted.
    public mutating func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var frames: [Data] = []
        while let frame = extractNextJPEGFrame() {
            frames.append(frame)
        }
        // Prevent unbounded buffer growth if stream contains garbage without JPEG markers.
        if buffer.count > 8 * 1024 * 1024 {
            buffer.removeAll(keepingCapacity: false)
        }
        return frames
    }

    private mutating func extractNextJPEGFrame() -> Data? {
        if let boundaryData,
           let boundaryRange = buffer.range(of: boundaryData) {
            let afterBoundary = boundaryRange.upperBound
            let crlf2 = Data([0x0D, 0x0A, 0x0D, 0x0A])
            let lf2 = Data([0x0A, 0x0A])
            let headerEnd: Data.Index?
            if let r = buffer.range(of: crlf2, in: afterBoundary..<buffer.endIndex) {
                headerEnd = r.upperBound
            } else if let r = buffer.range(of: lf2, in: afterBoundary..<buffer.endIndex) {
                headerEnd = r.upperBound
            } else {
                headerEnd = nil
            }

            if let bodyStart = headerEnd,
               let nextBoundary = buffer.range(of: boundaryData, in: bodyStart..<buffer.endIndex) {
                var slice = buffer.subdata(in: bodyStart..<nextBoundary.lowerBound)
                // Trim trailing CRLF before next boundary
                while slice.last == 0x0A || slice.last == 0x0D {
                    slice.removeLast()
                }
                buffer.removeSubrange(buffer.startIndex..<nextBoundary.lowerBound)
                if !slice.isEmpty {
                    return slice
                }
            }
        }

        // Fallback / marker-based extraction: JPEG SOI (0xFF 0xD8) -> EOI (0xFF 0xD9)
        guard let soi = buffer.range(of: Self.jpegSOI) else {
            return nil
        }
        guard let eoi = buffer.range(of: Self.jpegEOI, in: soi.upperBound..<buffer.endIndex) else {
            if soi.lowerBound > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<soi.lowerBound)
            }
            return nil
        }
        let frame = buffer.subdata(in: soi.lowerBound..<eoi.upperBound)
        buffer.removeSubrange(buffer.startIndex..<eoi.upperBound)
        return frame
    }
}

/// Tier 3 MJPEG software decoder converting JPEG frames via `ImageIO` into `CVPixelBuffer` & `CGImage`.
public final class MJPEGDecoder: @unchecked Sendable {
    public let cameraID: UUID
    public var extractLumaPlaneForAnalytics: Bool

    private let lock = OSAllocatedUnfairLock()
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0

    public init(cameraID: UUID, extractLumaPlaneForAnalytics: Bool = true) {
        self.cameraID = cameraID
        self.extractLumaPlaneForAnalytics = extractLumaPlaneForAnalytics
    }

    public func reset() {
        lock.lock()
        pixelBufferPool = nil
        poolWidth = 0
        poolHeight = 0
        lock.unlock()
    }

    /// Decodes a single JPEG image `Data` into a `DecodedVideoFrame` (and optional `CGImage`).
    public func decodeJPEG(
        _ jpegData: Data,
        timestamp: TimeInterval
    ) -> (frame: DecodedVideoFrame, cgImage: CGImage)? {
        guard !jpegData.isEmpty else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, options as CFDictionary),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let pixelBuffer = renderToPixelBuffer(cgImage: cgImage, width: width, height: height)
        let (lumaData, lumaStride): (Data?, Int)
        if extractLumaPlaneForAnalytics, let pixelBuffer {
            (lumaData, lumaStride) = VideoToolboxDecoder.extractLumaPlane(from: pixelBuffer)
        } else {
            (lumaData, lumaStride) = (nil, 0)
        }

        let frame = DecodedVideoFrame(
            cameraID: cameraID,
            timestamp: timestamp,
            receivedAt: Date(),
            width: width,
            height: height,
            pixelBuffer: pixelBuffer,
            lumaPlane: lumaData,
            lumaStride: lumaStride
        )
        return (frame, cgImage)
    }

    private func renderToPixelBuffer(cgImage: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        guard let pool = ensurePixelBufferPool(width: width, height: height) else {
            return nil
        }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pb
    }

    private func ensurePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        lock.lock()
        defer { lock.unlock() }
        if let existing = pixelBufferPool, poolWidth == width, poolHeight == height {
            return existing
        }

        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 3
        ]
        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]

        var newPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttrs as CFDictionary,
            pbAttrs as CFDictionary,
            &newPool
        )
        guard status == kCVReturnSuccess, let newPool else {
            return nil
        }
        pixelBufferPool = newPool
        poolWidth = width
        poolHeight = height
        return newPool
    }
}

private final class HLSObserverRegistry: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var kvoObservations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []

    func add(kvo: NSKeyValueObservation) {
        lock.lock()
        kvoObservations.append(kvo)
        lock.unlock()
    }

    func add(token: NSObjectProtocol) {
        lock.lock()
        notificationTokens.append(token)
        lock.unlock()
    }

    func invalidateAll() {
        lock.lock()
        let kvos = kvoObservations
        let tokens = notificationTokens
        kvoObservations.removeAll()
        notificationTokens.removeAll()
        lock.unlock()

        for obs in kvos {
            obs.invalidate()
        }
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// Tier 3 HLS / DASH / HTTP progressive adapter backed by `AVPlayer` and `AVPlayerItemVideoOutput`.
@MainActor
public final class HLSStreamAdapter {
    public let player: AVPlayer
    private var videoOutput: AVPlayerItemVideoOutput?
    private let observerRegistry = HLSObserverRegistry()
    private var lastPlaybackError: Error?

    public var onStatusChange: (@Sendable (AVPlayerItem.Status, Error?) -> Void)?
    public var onTimeControlStatusChange: (@Sendable (AVPlayer.TimeControlStatus) -> Void)?
    public var onPlaybackError: (@Sendable (Error) -> Void)?

    public var isActivelyPlaying: Bool {
        guard let item = player.currentItem else { return false }
        return item.status == .readyToPlay && (player.timeControlStatus == .playing || player.rate > 0)
    }

    public var currentError: Error? {
        player.currentItem?.error ?? lastPlaybackError
    }

    public var estimatedBitrateKbps: Double {
        guard let bitrate = player.currentItem?.accessLog()?.events.last?.indicatedBitrate,
              bitrate.isFinite,
              bitrate > 0 else {
            return 0
        }
        return bitrate / 1000.0
    }

    public init(player: AVPlayer = AVPlayer()) {
        self.player = player
        self.player.automaticallyWaitsToMinimizeStalling = true
    }

    deinit {
        observerRegistry.invalidateAll()
    }

    public func setMuted(_ muted: Bool) {
        player.isMuted = muted
    }

    public func ensureVideoOutputAttached() {
        guard videoOutput == nil, let item = player.currentItem else { return }
        let outputAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttrs)
        item.add(output)
        self.videoOutput = output
    }

    public func load(url: URL, headers: [String: String] = [:], enableVideoOutput: Bool = false) {
        stop()

        let options: [String: Any] = headers.isEmpty
            ? [:]
            : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options.isEmpty ? nil : options)
        let item = AVPlayerItem(asset: asset)

        if enableVideoOutput {
            let outputAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttrs)
            item.add(output)
            self.videoOutput = output
        }

        let statusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            let status = observed.status
            let err = observed.error
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == .failed {
                    self.lastPlaybackError = err
                }
                self.onStatusChange?(status, err)
            }
        }
        observerRegistry.add(kvo: statusObs)

        let timeControlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            let status = observedPlayer.timeControlStatus
            Task { @MainActor [weak self] in
                self?.onTimeControlStatusChange?(status)
            }
        }
        observerRegistry.add(kvo: timeControlObs)

        let failedToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let err = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
                ?? NSError(
                    domain: "IPCamsMedia.HLS",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "HLS playback failed to play to end"]
                )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastPlaybackError = err
                self.onPlaybackError?(err)
            }
        }
        observerRegistry.add(token: failedToken)

        let didPlayToEndToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let currentItem = self.player.currentItem else { return }
                currentItem.seek(to: .zero) { [weak self] finished in
                    guard finished else { return }
                    Task { @MainActor [weak self] in
                        self?.player.play()
                    }
                }
            }
        }
        observerRegistry.add(token: didPlayToEndToken)

        player.replaceCurrentItem(with: item)
        player.play()
    }

    public func copyCurrentFrame(cameraID: UUID, extractLuma: Bool = true) -> DecodedVideoFrame? {
        guard let output = videoOutput,
              let item = player.currentItem else { return nil }
        let hostTime = CACurrentMediaTime()
        let itemTime = output.itemTime(forHostTime: hostTime)
        guard itemTime.isValid, output.hasNewPixelBuffer(forItemTime: itemTime) else {
            return nil
        }
        var displayTime = CMTime.zero
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime) else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let (luma, stride) = extractLuma
            ? VideoToolboxDecoder.extractLumaPlane(from: pixelBuffer)
            : (nil, 0)

        let timestamp = displayTime.isValid ? displayTime.seconds : item.currentTime().seconds
        return DecodedVideoFrame(
            cameraID: cameraID,
            timestamp: timestamp.isFinite ? timestamp : 0,
            receivedAt: Date(),
            width: width,
            height: height,
            pixelBuffer: pixelBuffer,
            lumaPlane: luma,
            lumaStride: stride
        )
    }

    public func stop() {
        observerRegistry.invalidateAll()
        lastPlaybackError = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        videoOutput = nil
    }
}

/// Pluggable protocol for an optional software video decoder XCFramework (e.g., FFmpeg / `libavcodec`).
public protocol SoftwareDecoderBridge: Sendable {
    var decoderName: String { get }
    func open(
        codec: VideoCodecType,
        extradata: Data?,
        width: Int?,
        height: Int?
    ) async throws
    func decode(packet: EncodedMediaPacket, cameraID: UUID) async throws -> DecodedVideoFrame?
    func reset() async
    func close() async
}
