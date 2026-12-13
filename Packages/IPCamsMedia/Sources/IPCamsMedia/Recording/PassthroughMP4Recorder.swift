import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import IPCamsCore

/// Metadata describing a completed MP4 segment written by `PassthroughMP4Recorder`.
public struct RecordedSegmentInfo: Sendable, Equatable {
    public let cameraID: UUID
    public let fileURL: URL
    public let startedAt: Date
    public let endedAt: Date
    public let durationSeconds: TimeInterval
    public let byteSize: Int64
    public let wasPassthrough: Bool

    public init(
        cameraID: UUID,
        fileURL: URL,
        startedAt: Date,
        endedAt: Date,
        durationSeconds: TimeInterval,
        byteSize: Int64,
        wasPassthrough: Bool
    ) {
        self.cameraID = cameraID
        self.fileURL = fileURL
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.byteSize = byteSize
        self.wasPassthrough = wasPassthrough
    }
}

/// Errors thrown by `PassthroughMP4Recorder`.
public enum PassthroughRecorderError: Error, Sendable, Equatable {
    case writerInitializationFailed(String)
    case missingFormatDescription
    case unsupportedCodec(VideoCodecType)
    case writerFailed(String)
}

/// MP4 recorder using `AVAssetWriter` with zero-CPU passthrough (`outputSettings: nil`) for
/// H.264/H.265 compressed `CMSampleBuffer`s, plus an optional pixel-buffer re-encode path
/// for MJPEG streams or timestamp burn-in.
///
/// Supports automatic segment rotation by duration/MB, IDR-aligned start, and seamless
/// writer reopen when resolution/parameter-sets or audio formats change.
public actor PassthroughMP4Recorder {
    public let cameraID: UUID
    public let outputDirectory: URL
    public private(set) var settings: RecordingSettings

    private let fileManager: FileManager
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    private var currentFileURL: URL?
    private var isWriting = false
    private var sessionStarted = false
    private var isPassthroughMode = true
    private var parameterTracker = ParameterSetTracker()
    private var activeFormatDescription: CMVideoFormatDescription?
    private var activePixelSize: (width: Int, height: Int)?
    private var activeAudioSampleRate: Double?
    private var activeAudioChannels: Int?

    private var segmentStartDate: Date?
    private var segmentStartPTS: TimeInterval?
    private var lastVideoPTS: TimeInterval = 0
    private var estimatedBytesWritten: Int64 = 0

    private lazy var timestampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        return fmt
    }()

    public var onSegmentCompleted: (@Sendable (RecordedSegmentInfo) -> Void)?

    public init(
        cameraID: UUID,
        outputDirectory: URL,
        settings: RecordingSettings = RecordingSettings(),
        fileManager: FileManager = .default
    ) {
        self.cameraID = cameraID
        self.outputDirectory = outputDirectory
        self.settings = settings
        self.fileManager = fileManager
    }

    public func setOnSegmentCompleted(_ handler: (@Sendable (RecordedSegmentInfo) -> Void)?) {
        self.onSegmentCompleted = handler
    }

    public func updateSettings(_ newSettings: RecordingSettings) {
        self.settings = newSettings
    }

    public func startRecording() throws {
        guard !isWriting else { return }
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        isWriting = true
        sessionStarted = false
        parameterTracker.reset()
        activeFormatDescription = nil
        activePixelSize = nil
        activeAudioSampleRate = nil
        activeAudioChannels = nil
    }

    public func stopRecording() async -> RecordedSegmentInfo? {
        guard isWriting else { return nil }
        isWriting = false
        return await finalizeCurrentSegment()
    }

    /// Flushes a sequence of pre-recorded `EncodedMediaPacket`s (starting on an IDR) into a new/active recording.
    public func flushPreRecordingPackets(_ packets: [EncodedMediaPacket]) async throws {
        if !isWriting {
            try startRecording()
        }
        for packet in packets {
            try await appendEncodedVideoPacket(packet)
        }
    }

    // MARK: - Zero-CPU Passthrough Video Path

    /// Appends a compressed H.264/H.265 `EncodedMediaPacket` directly to `AVAssetWriter` with 0% CPU re-encode.
    public func appendEncodedVideoPacket(_ packet: EncodedMediaPacket) async throws {
        guard isWriting else { return }
        guard !settings.burnTimestamp else {
            // Caller should route decoded CVPixelBuffers through `appendPixelBufferFrame(_:)` when burnTimestamp is on.
            return
        }
        guard packet.codec == .h264 || packet.codec == .h265 else {
            throw PassthroughRecorderError.unsupportedCodec(packet.codec)
        }

        let prepared = NALFormatConverter.prepareSamplePayload(
            codec: packet.codec,
            annexBOrRawData: packet.data,
            fallbackVPS: packet.vps,
            fallbackSPS: packet.sps,
            fallbackPPS: packet.pps,
            width: packet.width,
            height: packet.height
        )
        let isKeyFrame = packet.isKeyFrame || prepared.containsIDR

        // Wait for an IDR before opening the first segment or switching format.
        if !sessionStarted && !isKeyFrame {
            return
        }

        let formatChanged = parameterTracker.updateIfNeeded(with: prepared.parameterSets)

        // Check segment rotation (duration / MB) or parameter set change on IDR boundaries.
        let shouldRotateForSize = shouldRotateSegment(currentPTS: packet.pts)
        if writer == nil || ((formatChanged || shouldRotateForSize) && isKeyFrame) {
            if writer != nil {
                _ = await finalizeCurrentSegment()
            }
            guard prepared.parameterSets.isCompleteForFormatDescription else {
                return
            }
            let fmtDesc = try NALFormatConverter.makeFormatDescription(from: prepared.parameterSets)
            try openPassthroughSegment(formatDescription: fmtDesc, pts: packet.pts)
        } else if formatChanged && !isKeyFrame {
            // Defer reopen until next IDR keyframe.
            return
        }

        guard let activeWriter = writer,
              let activeVideoInput = videoInput,
              let formatDescription = activeFormatDescription,
              !prepared.lengthPrefixedData.isEmpty else {
            return
        }

        if activeWriter.status == .failed {
            throw PassthroughRecorderError.writerFailed(activeWriter.error?.localizedDescription ?? "Unknown writer failure")
        }

        guard activeVideoInput.isReadyForMoreMediaData else {
            return
        }

        let sampleBuffer = try NALFormatConverter.makeSampleBuffer(
            lengthPrefixedData: prepared.lengthPrefixedData,
            formatDescription: formatDescription,
            pts: packet.pts,
            dts: packet.dts,
            isSync: isKeyFrame
        )

        if activeVideoInput.append(sampleBuffer) {
            lastVideoPTS = packet.pts
            estimatedBytesWritten += Int64(prepared.lengthPrefixedData.count)
        }
    }

    // MARK: - Re-encode PixelBuffer Path (MJPEG / Timestamp Burn-In)

    /// Appends a decoded `CVPixelBuffer` (used for MJPEG or when `burnTimestamp == true`),
    /// optionally burning the current timestamp onto the frame before H.264 encoding.
    public func appendPixelBufferFrame(_ frame: DecodedVideoFrame) async throws {
        guard isWriting, let pixelBuffer = frame.pixelBuffer else { return }

        let width = frame.width > 0 ? frame.width : CVPixelBufferGetWidth(pixelBuffer)
        let height = frame.height > 0 ? frame.height : CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        let sizeChanged = activePixelSize.map { $0.width != width || $0.height != height } ?? true
        let shouldRotate = shouldRotateSegment(currentPTS: frame.timestamp)

        if writer == nil || sizeChanged || shouldRotate || isPassthroughMode {
            if writer != nil {
                _ = await finalizeCurrentSegment()
            }
            try openReencodeSegment(width: width, height: height, pts: frame.timestamp)
        }

        guard let activeWriter = writer,
              let activeVideoInput = videoInput,
              let adaptor = pixelBufferAdaptor else {
            return
        }

        if activeWriter.status == .failed {
            throw PassthroughRecorderError.writerFailed(activeWriter.error?.localizedDescription ?? "Writer failed")
        }
        guard activeVideoInput.isReadyForMoreMediaData else { return }

        let bufferToWrite: CVPixelBuffer
        if settings.burnTimestamp {
            bufferToWrite = Self.burningTimestamp(
                timestampFormatter.string(from: frame.receivedAt),
                onto: pixelBuffer
            ) ?? pixelBuffer
        } else {
            bufferToWrite = pixelBuffer
        }

        let cmTime = CMTime(seconds: max(0, frame.timestamp), preferredTimescale: 90_000)
        if adaptor.append(bufferToWrite, withPresentationTime: cmTime) {
            lastVideoPTS = frame.timestamp
            estimatedBytesWritten += Int64(width * height / 8)
        }
    }

    // MARK: - Audio Track

    /// Appends decoded float PCM audio to the active MP4 segment (AAC-encoded by `AVAssetWriterInput`),
    /// automatically reopening the segment if audio sample rate or channel count changes.
    public func appendAudioPCMFrame(_ frame: AudioPCMFrame) async throws {
        guard isWriting, sessionStarted, !frame.samples.isEmpty else { return }

        let rate = max(8000, frame.sampleRate)
        let channels = max(1, min(2, frame.channelCount))

        if let prevRate = activeAudioSampleRate,
           let prevCh = activeAudioChannels,
           (prevRate != rate || prevCh != channels) {
            // Audio config changed mid-recording: rotate cleanly so writer reconfigures audio input.
            _ = await finalizeCurrentSegment()
            return
        }

        guard let activeWriter = writer else { return }

        if audioInput == nil && activeWriter.status == .writing {
            // Audio input must be added before startWriting(); record config so next segment includes audio.
            activeAudioSampleRate = rate
            activeAudioChannels = channels
            return
        }

        guard let activeAudioInput = audioInput,
              activeAudioInput.isReadyForMoreMediaData else {
            return
        }

        if let sampleBuffer = makePCMSampleBuffer(frame: frame) {
            activeAudioInput.append(sampleBuffer)
        }
    }

    // MARK: - Private Writer Lifecycle

    private func openPassthroughSegment(formatDescription: CMVideoFormatDescription, pts: TimeInterval) throws {
        let url = makeSegmentFileURL()
        let newWriter = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let vInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: formatDescription
        )
        vInput.expectsMediaDataInRealTime = true
        guard newWriter.canAdd(vInput) else {
            throw PassthroughRecorderError.writerInitializationFailed("Cannot add passthrough video input")
        }
        newWriter.add(vInput)

        let aInput = attachAudioInputIfConfigured(to: newWriter)

        guard newWriter.startWriting() else {
            throw PassthroughRecorderError.writerInitializationFailed(
                newWriter.error?.localizedDescription ?? "startWriting failed"
            )
        }
        let startTime = CMTime(seconds: max(0, pts), preferredTimescale: 90_000)
        newWriter.startSession(atSourceTime: startTime)

        self.writer = newWriter
        self.videoInput = vInput
        self.audioInput = aInput
        self.pixelBufferAdaptor = nil
        self.currentFileURL = url
        self.isPassthroughMode = true
        self.activeFormatDescription = formatDescription
        self.sessionStarted = true
        self.segmentStartDate = Date()
        self.segmentStartPTS = pts
        self.lastVideoPTS = pts
        self.estimatedBytesWritten = 0
    }

    private func openReencodeSegment(width: Int, height: Int, pts: TimeInterval) throws {
        let url = makeSegmentFileURL()
        let newWriter = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(500_000, width * height * 2),
                AVVideoExpectedSourceFrameRateKey: 15
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: pbAttrs
        )

        guard newWriter.canAdd(vInput) else {
            throw PassthroughRecorderError.writerInitializationFailed("Cannot add re-encode video input")
        }
        newWriter.add(vInput)

        let aInput = attachAudioInputIfConfigured(to: newWriter)

        guard newWriter.startWriting() else {
            throw PassthroughRecorderError.writerInitializationFailed(
                newWriter.error?.localizedDescription ?? "startWriting failed"
            )
        }
        let startTime = CMTime(seconds: max(0, pts), preferredTimescale: 90_000)
        newWriter.startSession(atSourceTime: startTime)

        self.writer = newWriter
        self.videoInput = vInput
        self.audioInput = aInput
        self.pixelBufferAdaptor = adaptor
        self.currentFileURL = url
        self.isPassthroughMode = false
        self.activePixelSize = (width, height)
        self.sessionStarted = true
        self.segmentStartDate = Date()
        self.segmentStartPTS = pts
        self.lastVideoPTS = pts
        self.estimatedBytesWritten = 0
    }

    private func attachAudioInputIfConfigured(to assetWriter: AVAssetWriter) -> AVAssetWriterInput? {
        guard let rate = activeAudioSampleRate, let channels = activeAudioChannels else {
            return nil
        }
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 64_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        if assetWriter.canAdd(aInput) {
            assetWriter.add(aInput)
            return aInput
        }
        return nil
    }

    private func finalizeCurrentSegment() async -> RecordedSegmentInfo? {
        guard let activeWriter = writer, let fileURL = currentFileURL else {
            resetSegmentState()
            return nil
        }

        let startDate = segmentStartDate ?? Date()
        let duration = max(0, lastVideoPTS - (segmentStartPTS ?? lastVideoPTS))
        let wasPassthrough = isPassthroughMode

        videoInput?.markAsFinished()
        audioInput?.markAsFinished()

        if activeWriter.status == .writing {
            await withCheckedContinuation { continuation in
                activeWriter.finishWriting {
                    continuation.resume()
                }
            }
        }

        resetSegmentState()

        let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path)
        let byteSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard byteSize > 0 else {
            try? fileManager.removeItem(at: fileURL)
            return nil
        }

        let info = RecordedSegmentInfo(
            cameraID: cameraID,
            fileURL: fileURL,
            startedAt: startDate,
            endedAt: Date(),
            durationSeconds: duration,
            byteSize: byteSize,
            wasPassthrough: wasPassthrough
        )
        onSegmentCompleted?(info)
        return info
    }

    private func resetSegmentState() {
        writer = nil
        videoInput = nil
        audioInput = nil
        pixelBufferAdaptor = nil
        currentFileURL = nil
        sessionStarted = false
        segmentStartDate = nil
        segmentStartPTS = nil
        estimatedBytesWritten = 0
    }

    private func shouldRotateSegment(currentPTS: TimeInterval) -> Bool {
        guard sessionStarted else { return false }
        let maxDuration = TimeInterval(settings.maxSegmentMinutes) * 60.0
        let maxBytes = Int64(settings.maxSegmentMB) * 1_048_576
        if let startPTS = segmentStartPTS, (currentPTS - startPTS) >= maxDuration {
            return true
        }
        return estimatedBytesWritten >= maxBytes
    }

    private func makeSegmentFileURL() -> URL {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let suffix = UUID().uuidString.prefix(6)
        return outputDirectory.appendingPathComponent("cam-\(cameraID.uuidString)-\(stamp)-\(suffix).mp4")
    }

    private func makePCMSampleBuffer(frame: AudioPCMFrame) -> CMSampleBuffer? {
        let byteCount = frame.samples.count * MemoryLayout<Float>.size
        guard byteCount > 0 else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: frame.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(frame.channelCount * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(frame.channelCount * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(frame.channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else { return nil }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        guard CMBlockBufferAssureBlockMemory(blockBuffer) == kCMBlockBufferNoErr else { return nil }

        let copyStatus = frame.samples.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        let numSamples = CMItemCount(frame.samples.count / max(1, frame.channelCount))
        let pts = CMTime(seconds: max(0, frame.timestamp), preferredTimescale: Int32(max(8000, frame.sampleRate)))
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: numSamples,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        return createStatus == noErr ? sampleBuffer : nil
    }

    /// Renders a legible timestamp pill in the bottom-left corner of a BGRA `CVPixelBuffer`.
    private static func burningTimestamp(_ text: String, onto source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard width > 0, height > 0 else { return nil }

        var copyBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &copyBuffer
        ) == kCVReturnSuccess, let dst = copyBuffer else {
            return nil
        }

        let ciSource = CIImage(cvPixelBuffer: source)
        let ciContext = CIContext(options: nil)
        ciContext.render(ciSource, to: dst)

        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        guard let base = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(dst)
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

        let fontSize = max(12.0, CGFloat(height) * 0.032)
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1.0, alpha: 1.0)
        ]
        let attrString = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            attributes as CFDictionary
        )
        guard let attrString else { return dst }
        let line = CTLineCreateWithAttributedString(attrString)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)

        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let boxRect = CGRect(
            x: 12,
            y: 12,
            width: bounds.width + padX * 2,
            height: bounds.height + padY * 2
        )
        ctx.setFillColor(CGColor(gray: 0.0, alpha: 0.6))
        ctx.fill(boxRect)

        ctx.textPosition = CGPoint(x: boxRect.minX + padX, y: boxRect.minY + padY - bounds.minY)
        CTLineDraw(line, ctx)
        return dst
    }
}
