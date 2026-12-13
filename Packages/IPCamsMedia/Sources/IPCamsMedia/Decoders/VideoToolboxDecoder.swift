import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

/// Output pixel format requested from VideoToolbox (`VTDecompressionSession`).
public enum VideoToolboxOutputFormat: Sendable, Equatable {
    /// `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` (NV12) — half the memory bandwidth of BGRA, ideal for Motion/AI.
    case nv12
    /// `kCVPixelFormatType_32BGRA` — ideal for direct CoreImage / CGImage snapshot rendering.
    case bgra

    var osType: OSType {
        switch self {
        case .nv12:
            return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case .bgra:
            return kCVPixelFormatType_32BGRA
        }
    }
}

/// Errors thrown by `VideoToolboxDecoder`.
public enum VideoToolboxDecoderError: Error, Sendable, Equatable {
    case unsupportedCodec(VideoCodecType)
    case sessionCreationFailed(OSStatus)
    case decodeFailed(OSStatus)
}

/// Tier 2 Hardware Video Decoder (`VTDecompressionSession`) decoding H.264/H.265 into `CVPixelBuffer`
/// (`NV12` / `BGRA`) for Motion Detection, CoreML/Vision AI, Snapshots, and Timestamp burn-in.
public final class VideoToolboxDecoder: @unchecked Sendable {
    public let cameraID: UUID
    public let outputFormat: VideoToolboxOutputFormat
    public var extractLumaPlaneForAnalytics: Bool

    private let lock = OSAllocatedUnfairLock()
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var parameterTracker = ParameterSetTracker()
    private var currentEpoch: UInt64 = 0
    private var waitingForIDR: Bool = true

    public var onDecodedFrame: (@Sendable (DecodedVideoFrame) -> Void)?
    public var onError: (@Sendable (Error) -> Void)?

    public init(
        cameraID: UUID,
        outputFormat: VideoToolboxOutputFormat = .nv12,
        extractLumaPlaneForAnalytics: Bool = true
    ) {
        self.cameraID = cameraID
        self.outputFormat = outputFormat
        self.extractLumaPlaneForAnalytics = extractLumaPlaneForAnalytics
    }

    deinit {
        invalidateSession()
    }

    public func reset(streamEpoch: UInt64? = nil) {
        lock.lock()
        if let streamEpoch {
            currentEpoch = streamEpoch
        }
        waitingForIDR = true
        parameterTracker.reset()
        let oldSession = session
        session = nil
        formatDescription = nil
        lock.unlock()

        if let oldSession {
            VTDecompressionSessionWaitForAsynchronousFrames(oldSession)
            VTDecompressionSessionInvalidate(oldSession)
        }
    }

    public func invalidateSession() {
        reset(streamEpoch: nil)
    }

    /// Decodes an encoded H.264/H.265 packet synchronously via VideoToolbox and returns the decoded frame if produced.
    @discardableResult
    public func decode(_ packet: EncodedMediaPacket) -> DecodedVideoFrame? {
        guard packet.codec == .h264 || packet.codec == .h265 else {
            return nil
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

        lock.lock()

        if packet.streamEpoch != currentEpoch {
            if packet.streamEpoch > currentEpoch {
                currentEpoch = packet.streamEpoch
                waitingForIDR = true
                parameterTracker.reset()
                if let old = session {
                    VTDecompressionSessionInvalidate(old)
                    session = nil
                }
                formatDescription = nil
            } else {
                lock.unlock()
                return nil
            }
        }

        if waitingForIDR && !isKeyFrame {
            lock.unlock()
            return nil
        }

        let needsRebuild = parameterTracker.updateIfNeeded(with: prepared.parameterSets)
            || session == nil
            || formatDescription == nil

        if needsRebuild {
            guard prepared.parameterSets.isCompleteForFormatDescription else {
                lock.unlock()
                return nil
            }
            do {
                let newDesc = try NALFormatConverter.makeFormatDescription(from: prepared.parameterSets)
                let newSession = try createDecompressionSession(formatDescription: newDesc)
                if let old = session {
                    VTDecompressionSessionInvalidate(old)
                }
                formatDescription = newDesc
                session = newSession
            } catch {
                lock.unlock()
                onError?(error)
                return nil
            }
        }

        guard let activeSession = session,
              let activeFormatDesc = formatDescription,
              !prepared.lengthPrefixedData.isEmpty else {
            lock.unlock()
            return nil
        }

        let shouldExtractLuma = extractLumaPlaneForAnalytics
        let camID = cameraID
        let callback = onDecodedFrame
        let errorCallback = onError
        lock.unlock()

        let sampleBuffer: CMSampleBuffer
        do {
            sampleBuffer = try NALFormatConverter.makeSampleBuffer(
                lengthPrefixedData: prepared.lengthPrefixedData,
                formatDescription: activeFormatDesc,
                pts: packet.pts,
                dts: packet.dts,
                isSync: isKeyFrame
            )
        } catch {
            errorCallback?(error)
            return nil
        }

        // Capture decoded pixelBuffer synchronously (no _EnableAsynchronousDecompression flag)
        final class OutputBox: @unchecked Sendable {
            var frame: DecodedVideoFrame?
            var status: OSStatus = noErr
        }
        let box = OutputBox()
        var infoFlags = VTDecodeInfoFlags()

        let decodeStatus = VTDecompressionSessionDecodeFrameWithOutputHandler(
            activeSession,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, presentationTimeStamp, _ in
            box.status = status
            guard status == noErr, let pixelBuffer = imageBuffer else { return }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let (lumaData, lumaStride) = shouldExtractLuma
                ? Self.extractLumaPlane(from: pixelBuffer)
                : (nil, 0)

            let ptsSeconds = presentationTimeStamp.isValid ? presentationTimeStamp.seconds : packet.pts
            box.frame = DecodedVideoFrame(
                cameraID: camID,
                timestamp: ptsSeconds,
                receivedAt: Date(),
                width: width,
                height: height,
                pixelBuffer: pixelBuffer,
                lumaPlane: lumaData,
                lumaStride: lumaStride
            )
        }

        if decodeStatus != noErr || box.status != noErr {
            let errCode = decodeStatus != noErr ? decodeStatus : box.status
            if errCode == kVTInvalidSessionErr || errCode == kVTVideoDecoderBadDataErr {
                reset(streamEpoch: nil)
            }
            errorCallback?(VideoToolboxDecoderError.decodeFailed(errCode))
            return nil
        }

        if let frame = box.frame {
            lock.lock()
            waitingForIDR = false
            lock.unlock()
            callback?(frame)
            return frame
        }
        return nil
    }

    // MARK: - Private

    private func createDecompressionSession(formatDescription: CMVideoFormatDescription) throws -> VTDecompressionSession {
        var decoderSpecification: [String: Any] = [:]
        #if os(macOS)
        decoderSpecification[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String] = true
        #endif

        let imageBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: outputFormat.osType,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpecification.isEmpty ? nil : (decoderSpecification as CFDictionary),
            imageBufferAttributes: imageBufferAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let created = newSession else {
            throw VideoToolboxDecoderError.sessionCreationFailed(status)
        }
        return created
    }

    /// Extracts plane 0 (Y-luma for NV12, or luminance fallback for BGRA) for zero-allocation analytics.
    public static func extractLumaPlane(from pixelBuffer: CVPixelBuffer) -> (Data?, Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        if CVPixelBufferIsPlanar(pixelBuffer) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
                return (nil, 0)
            }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let byteCount = stride * height
            guard byteCount > 0 else { return (nil, 0) }
            return (Data(bytes: base, count: byteCount), stride)
        } else {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                return (nil, 0)
            }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var luma = Data(count: width * height)
            luma.withUnsafeMutableBytes { dstRaw in
                guard let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for y in 0..<height {
                    let rowPtr = ptr + y * bytesPerRow
                    let dstRow = dst + y * width
                    for x in 0..<width {
                        let px = x * 4
                        // BT.601 integer luma approximation from BGRA
                        let b = Int(rowPtr[px])
                        let g = Int(rowPtr[px + 1])
                        let r = Int(rowPtr[px + 2])
                        dstRow[x] = UInt8(clamping: (77 * r + 150 * g + 29 * b) >> 8)
                    }
                }
            }
            return (luma, width)
        }
    }
}
