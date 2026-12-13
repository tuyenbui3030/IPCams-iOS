import Foundation
import IPCamsCore
import IPCamsMedia
#if canImport(Accelerate)
import Accelerate
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif

/// Configuration for the 4-layer false-alarm resistant `MotionDetector`.
public struct MotionDetectorConfiguration: Codable, Sendable, Equatable {
    /// Layer 1: Initial and post-gap warmup suppression window in seconds (default `3.0`).
    public var warmupDuration: TimeInterval
    /// Layer 1: Frame gap threshold in seconds that resets warmup (default `10.0`).
    public var networkGapResetSeconds: TimeInterval
    /// Layer 2: Minimum interval between luma analyses in seconds (default `0.5` = 2 Hz).
    public var minAnalysisInterval: TimeInterval
    /// Layer 3: Maximum time window for the second motion hit to confirm (default `30.0`).
    public var debounceWindowSeconds: TimeInterval
    /// Detection sensitivity in `[0.0, 1.0]` (higher = more sensitive).
    public var sensitivity: Double
    /// 16x9 boolean motion zone grid mask.
    public var mask: MotionGridMask
    /// Downscaled analysis luma width (default `160` = 10 px per 16x9 column).
    public var analysisWidth: Int
    /// Downscaled analysis luma height (default `90` = 10 px per 16x9 row).
    public var analysisHeight: Int

    public static let `default` = MotionDetectorConfiguration()

    public init(
        warmupDuration: TimeInterval = 3.0,
        networkGapResetSeconds: TimeInterval = 10.0,
        minAnalysisInterval: TimeInterval = 0.5,
        debounceWindowSeconds: TimeInterval = 30.0,
        sensitivity: Double = 0.5,
        mask: MotionGridMask = .allEnabled,
        analysisWidth: Int = 160,
        analysisHeight: Int = 90
    ) {
        self.warmupDuration = max(0.0, warmupDuration)
        self.networkGapResetSeconds = max(0.0, networkGapResetSeconds)
        self.minAnalysisInterval = max(0.0, minAnalysisInterval)
        self.debounceWindowSeconds = max(0.0, debounceWindowSeconds)
        self.sensitivity = min(max(sensitivity, 0.0), 1.0)
        self.mask = mask
        self.analysisWidth = max(MotionGridMask.columns, analysisWidth)
        self.analysisHeight = max(MotionGridMask.rows, analysisHeight)
    }

    public init(settings: MotionSettings) {
        self.init(
            sensitivity: settings.sensitivity,
            mask: MotionGridMask(settings: settings)
        )
    }
}

/// Internal debounce phase of `MotionDetector`.
public enum MotionDetectorState: String, Codable, Sendable, Equatable {
    case warmup
    case idle
    case waitingToRepeat
}

/// Confirmed motion event produced after passing all 4 detection layers.
public struct MotionDetectionResult: @unchecked Sendable {
    public let id: UUID
    public let cameraID: UUID
    /// The first frame that triggered Layer 3 (`waitingToRepeat`), captured right as the object entered.
    public let firstFrame: DecodedVideoFrame
    /// The second frame that confirmed repeated motion within the debounce window.
    public let confirmationFrame: DecodedVideoFrame
    /// Timestamp when the motion was first detected (timestamp of `firstFrame`).
    public let firstDetectedAt: Date
    /// Timestamp when the second motion hit confirmed the event.
    public let timestamp: Date
    /// Active 16x9 cells that registered motion (already masked by the zone grid).
    public let activeCells: MotionGridMask
    /// Layer 4 normalized bounding box enclosing all active motion cells.
    public let roiNormalized: NormalizedRect
    /// Normalized motion intensity / active area score in `[0.0, 1.0]`.
    public let motionScore: Double

    public init(
        id: UUID = UUID(),
        cameraID: UUID,
        firstFrame: DecodedVideoFrame,
        confirmationFrame: DecodedVideoFrame,
        firstDetectedAt: Date,
        timestamp: Date,
        activeCells: MotionGridMask,
        roiNormalized: NormalizedRect,
        motionScore: Double
    ) {
        self.id = id
        self.cameraID = cameraID
        self.firstFrame = firstFrame
        self.confirmationFrame = confirmationFrame
        self.firstDetectedAt = firstDetectedAt
        self.timestamp = timestamp
        self.activeCells = activeCells
        self.roiNormalized = roiNormalized
        self.motionScore = min(max(motionScore, 0.0), 1.0)
    }

    /// Converts this confirmed motion result into a persistable `CameraEvent`.
    public func toCameraEvent(cameraName: String) -> CameraEvent {
        CameraEvent(
            cameraID: cameraID,
            cameraName: cameraName,
            kind: .motion,
            source: .local,
            timestamp: timestamp,
            confidence: motionScore,
            roiNormalized: roiNormalized
        )
    }
}

/// 4-Layer False-Alarm Resistant Motion Detector:
/// 1. Warmup (3s on start or after >10s network gap)
/// 2. 2 Hz throttling (max 1 analysis per 0.5s on downscaled luma)
/// 3. 2-Frame debounce (buffers first frame in `waitingToRepeat`, confirms within 30s)
/// 4. Motion ROI calculation from active 16x9 grid cells
public actor MotionDetector {
    private struct PendingMotion {
        let firstFrame: DecodedVideoFrame
        let detectedAt: Date
        let activeCells: MotionGridMask
    }

    public private(set) var configuration: MotionDetectorConfiguration
    public private(set) var state: MotionDetectorState

    private var warmupStartDate: Date?
    private var lastFrameDate: Date?
    private var lastAnalyzedDate: Date?
    private var baselineLuma: [UInt8]?
    private var pendingMotion: PendingMotion?

    public init(configuration: MotionDetectorConfiguration = .default) {
        self.configuration = configuration
        self.state = configuration.warmupDuration > 0 ? .warmup : .idle
    }

    public convenience init(settings: MotionSettings) {
        self.init(configuration: MotionDetectorConfiguration(settings: settings))
    }

    /// Updates sensitivity and grid mask without resetting warmup state unless requested.
    public func updateSettings(_ settings: MotionSettings) {
        configuration.sensitivity = min(max(settings.sensitivity, 0.0), 1.0)
        configuration.mask = MotionGridMask(settings: settings)
    }

    /// Updates the full configuration.
    public func updateConfiguration(_ newConfiguration: MotionDetectorConfiguration) {
        configuration = newConfiguration
    }

    /// Resets detector state (clears baseline, pending motion, and restarts warmup).
    public func reset(at date: Date? = nil) {
        warmupStartDate = date
        lastFrameDate = nil
        lastAnalyzedDate = nil
        baselineLuma = nil
        pendingMotion = nil
        state = configuration.warmupDuration > 0 ? .warmup : .idle
    }

    /// Processes a decoded video frame through all 4 false-alarm-resistant motion layers.
    ///
    /// - Parameters:
    ///   - frame: Decoded video frame containing either a `CVPixelBuffer` or raw `lumaPlane`.
    ///   - now: Optional evaluation timestamp override (defaults to `frame.receivedAt`).
    /// - Returns: A confirmed `MotionDetectionResult` carrying the FIRST captured frame when
    ///   repeated motion confirms within `debounceWindowSeconds`, or `nil` otherwise.
    public func process(frame: DecodedVideoFrame, now: Date? = nil) -> MotionDetectionResult? {
        let frameTime = now ?? frame.receivedAt

        // Layer 1a: Check for network gap > 10.0s before updating frame clock.
        if let previousFrameTime = lastFrameDate,
           frameTime.timeIntervalSince(previousFrameTime) > configuration.networkGapResetSeconds {
            resetForNetworkGap(at: frameTime)
        }
        if warmupStartDate == nil {
            warmupStartDate = frameTime
        }
        lastFrameDate = frameTime

        // Expire stale pending first-motion frame if > 30.0s elapsed.
        if let pending = pendingMotion,
           frameTime.timeIntervalSince(pending.detectedAt) > configuration.debounceWindowSeconds {
            pendingMotion = nil
            state = .idle
        }

        // Layer 2: 2 Hz throttle (at most once every 0.5s).
        if let lastAnalyzed = lastAnalyzedDate,
           frameTime.timeIntervalSince(lastAnalyzed) < configuration.minAnalysisInterval {
            return nil
        }

        guard let currentLuma = Self.extractDownscaledLuma(
            from: frame,
            targetWidth: configuration.analysisWidth,
            targetHeight: configuration.analysisHeight
        ) else {
            return nil
        }

        lastAnalyzedDate = frameTime

        // Layer 1b: 3.0s Warmup suppression (updates baseline while exposure/IR-cut settles).
        if let warmupStart = warmupStartDate,
           frameTime.timeIntervalSince(warmupStart) < configuration.warmupDuration {
            baselineLuma = currentLuma
            pendingMotion = nil
            state = .warmup
            return nil
        }

        if state == .warmup {
            state = .idle
        }

        guard let previousLuma = baselineLuma,
              previousLuma.count == currentLuma.count else {
            baselineLuma = currentLuma
            return nil
        }

        // Evaluate 16x9 masked grid motion.
        let evaluation = evaluateGridMotion(current: currentLuma, baseline: previousLuma)

        guard !evaluation.activeCells.isEmpty else {
            // No motion detected: refresh baseline slowly/cleanly while idle.
            if pendingMotion == nil {
                baselineLuma = currentLuma
            }
            return nil
        }

        // Layer 3: 2-Frame Debounce.
        if let pending = pendingMotion {
            // Confirm only if within 30s window (already checked >30s expiry above).
            let unionCells = mergeActiveCells(pending.activeCells, evaluation.activeCells)
            let roi = unionCells.activeNormalizedBoundingBox()
                ?? evaluation.activeCells.activeNormalizedBoundingBox()
                ?? .unit

            pendingMotion = nil
            state = .idle
            // Update baseline to confirmed scene so stationary objects don't re-trigger immediately.
            baselineLuma = currentLuma

            return MotionDetectionResult(
                cameraID: frame.cameraID,
                firstFrame: pending.firstFrame,
                confirmationFrame: frame,
                firstDetectedAt: pending.detectedAt,
                timestamp: frameTime,
                activeCells: unionCells,
                roiNormalized: roi,
                motionScore: evaluation.score
            )
        } else {
            // First motion hit: buffer frame and enter waitingToRepeat without firing alert.
            pendingMotion = PendingMotion(
                firstFrame: frame,
                detectedAt: frameTime,
                activeCells: evaluation.activeCells
            )
            state = .waitingToRepeat
            return nil
        }
    }

    // MARK: - Private Helpers

    private func resetForNetworkGap(at date: Date) {
        warmupStartDate = date
        lastAnalyzedDate = nil
        baselineLuma = nil
        pendingMotion = nil
        state = configuration.warmupDuration > 0 ? .warmup : .idle
    }

    private func evaluateGridMotion(
        current: [UInt8],
        baseline: [UInt8]
    ) -> (activeCells: MotionGridMask, score: Double) {
        let width = configuration.analysisWidth
        let height = configuration.analysisHeight
        let cols = MotionGridMask.columns
        let rows = MotionGridMask.rows

        let sensitivity = min(max(configuration.sensitivity, 0.0), 1.0)
        // Sensitivity 0.0 -> 55 luma diff, 0.5 -> 33, 1.0 -> 10
        let pixelDiffThreshold = Int((55.0 - sensitivity * 45.0).rounded())
        // Sensitivity 0.0 -> 25% of cell pixels, 0.5 -> 16%, 1.0 -> 7%
        let minChangedFraction = 0.25 - sensitivity * 0.18

        var activeMatrix = Array(
            repeating: Array(repeating: false, count: cols),
            count: rows
        )
        var enabledCellCount = 0
        var activeCellCount = 0
        var totalMaxRatio = 0.0

        for row in 0..<rows {
            let yStart = (row * height) / rows
            let yEnd = ((row + 1) * height) / rows
            for col in 0..<cols {
                guard configuration.mask.isEnabled(column: col, row: row) else {
                    continue
                }
                enabledCellCount += 1

                let xStart = (col * width) / cols
                let xEnd = ((col + 1) * width) / cols
                let cellPixels = max(1, (xEnd - xStart) * (yEnd - yStart))

                var changedPixels = 0
                for y in yStart..<yEnd {
                    let rowOffset = y * width
                    for x in xStart..<xEnd {
                        let idx = rowOffset + x
                        let diff = abs(Int(current[idx]) - Int(baseline[idx]))
                        if diff >= pixelDiffThreshold {
                            changedPixels += 1
                        }
                    }
                }

                let changedFraction = Double(changedPixels) / Double(cellPixels)
                if changedFraction >= minChangedFraction {
                    activeMatrix[row][col] = true
                    activeCellCount += 1
                    totalMaxRatio += changedFraction
                }
            }
        }

        let activeMask = MotionGridMask(cells: activeMatrix)
        let score: Double
        if enabledCellCount > 0 && activeCellCount > 0 {
            let areaFactor = Double(activeCellCount) / Double(enabledCellCount)
            let intensityFactor = totalMaxRatio / Double(activeCellCount)
            score = min(1.0, max(areaFactor, intensityFactor * 0.5 + areaFactor * 0.5))
        } else {
            score = 0.0
        }
        return (activeMask, score)
    }

    private func mergeActiveCells(_ first: MotionGridMask, _ second: MotionGridMask) -> MotionGridMask {
        var merged = Array(
            repeating: Array(repeating: false, count: MotionGridMask.columns),
            count: MotionGridMask.rows
        )
        for row in 0..<MotionGridMask.rows {
            for col in 0..<MotionGridMask.columns {
                merged[row][col] = first[row, col] || second[row, col]
            }
        }
        return MotionGridMask(cells: merged)
    }

    // MARK: - Luma Extraction & Downscaling

    /// Extracts and downscales the luma plane from a `DecodedVideoFrame` into `targetWidth x targetHeight` 8-bit luma bytes.
    internal static func extractDownscaledLuma(
        from frame: DecodedVideoFrame,
        targetWidth: Int,
        targetHeight: Int
    ) -> [UInt8]? {
        guard frame.width > 0, frame.height > 0, targetWidth > 0, targetHeight > 0 else {
            return nil
        }

        #if canImport(CoreVideo)
        if let pixelBuffer = frame.pixelBuffer {
            if let luma = extractLumaFromPixelBuffer(
                pixelBuffer,
                targetWidth: targetWidth,
                targetHeight: targetHeight
            ) {
                return luma
            }
        }
        #endif

        if let lumaPlane = frame.lumaPlane {
            let stride = frame.lumaStride > 0 ? frame.lumaStride : frame.width
            return downscaleLumaPlane(
                lumaPlane,
                srcWidth: frame.width,
                srcHeight: frame.height,
                srcStride: stride,
                dstWidth: targetWidth,
                dstHeight: targetHeight
            )
        }

        return nil
    }

    #if canImport(CoreVideo)
    private static func extractLumaFromPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        targetWidth: Int,
        targetHeight: Int
    ) -> [UInt8]? {
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        if CVPixelBufferIsPlanar(pixelBuffer), CVPixelBufferGetPlaneCount(pixelBuffer) > 0 {
            guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
                return nil
            }
            let srcWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let srcHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let srcStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)

            #if canImport(Accelerate)
            var output = [UInt8](repeating: 0, count: targetWidth * targetHeight)
            var srcBuffer = vImage_Buffer(
                data: baseAddress,
                height: vImagePixelCount(srcHeight),
                width: vImagePixelCount(srcWidth),
                rowBytes: srcStride
            )
            let status: vImage_Error = output.withUnsafeMutableBytes { dstRaw in
                var dstBuffer = vImage_Buffer(
                    data: dstRaw.baseAddress,
                    height: vImagePixelCount(targetHeight),
                    width: vImagePixelCount(targetWidth),
                    rowBytes: targetWidth
                )
                return vImageScale_Planar8(
                    &srcBuffer,
                    &dstBuffer,
                    nil,
                    vImage_Flags(kvImageNoFlags)
                )
            }
            if status == kvImageNoError {
                return output
            }
            #endif

            let byteCount = srcHeight * srcStride
            let data = Data(bytes: baseAddress, count: byteCount)
            return downscaleLumaPlane(
                data,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                srcStride: srcStride,
                dstWidth: targetWidth,
                dstHeight: targetHeight
            )
        } else {
            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                return nil
            }
            let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
            let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
            let srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

            #if canImport(Accelerate)
            if pixelFormat == kCVPixelFormatType_OneComponent8 {
                var output = [UInt8](repeating: 0, count: targetWidth * targetHeight)
                var srcBuffer = vImage_Buffer(
                    data: baseAddress,
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcStride
                )
                let status: vImage_Error = output.withUnsafeMutableBytes { dstRaw in
                    var dstBuffer = vImage_Buffer(
                        data: dstRaw.baseAddress,
                        height: vImagePixelCount(targetHeight),
                        width: vImagePixelCount(targetWidth),
                        rowBytes: targetWidth
                    )
                    return vImageScale_Planar8(
                        &srcBuffer,
                        &dstBuffer,
                        nil,
                        vImage_Flags(kvImageNoFlags)
                    )
                }
                if status == kvImageNoError {
                    return output
                }
            } else if pixelFormat == kCVPixelFormatType_32BGRA || pixelFormat == kCVPixelFormatType_32ARGB {
                var scaledRGBA = [UInt8](repeating: 0, count: targetWidth * targetHeight * 4)
                var srcBuffer = vImage_Buffer(
                    data: baseAddress,
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcStride
                )
                let scaleStatus: vImage_Error = scaledRGBA.withUnsafeMutableBytes { dstRaw in
                    var dstBuffer = vImage_Buffer(
                        data: dstRaw.baseAddress,
                        height: vImagePixelCount(targetHeight),
                        width: vImagePixelCount(targetWidth),
                        rowBytes: targetWidth * 4
                    )
                    return vImageScale_ARGB8888(
                        &srcBuffer,
                        &dstBuffer,
                        nil,
                        vImage_Flags(kvImageNoFlags)
                    )
                }
                if scaleStatus == kvImageNoError {
                    var luma = [UInt8](repeating: 0, count: targetWidth * targetHeight)
                    let isBGRA = (pixelFormat == kCVPixelFormatType_32BGRA)
                    for i in 0..<(targetWidth * targetHeight) {
                        let base = i * 4
                        let r: Int
                        let g: Int
                        let b: Int
                        if isBGRA {
                            b = Int(scaledRGBA[base])
                            g = Int(scaledRGBA[base + 1])
                            r = Int(scaledRGBA[base + 2])
                        } else {
                            r = Int(scaledRGBA[base + 1])
                            g = Int(scaledRGBA[base + 2])
                            b = Int(scaledRGBA[base + 3])
                        }
                        // ITU-R BT.601 luma approximation: (77*R + 150*G + 29*B) >> 8
                        luma[i] = UInt8(clamping: (77 * r + 150 * g + 29 * b) >> 8)
                    }
                    return luma
                }
            }
            #endif

            if pixelFormat == kCVPixelFormatType_OneComponent8 {
                let data = Data(bytes: baseAddress, count: srcHeight * srcStride)
                return downscaleLumaPlane(
                    data,
                    srcWidth: srcWidth,
                    srcHeight: srcHeight,
                    srcStride: srcStride,
                    dstWidth: targetWidth,
                    dstHeight: targetHeight
                )
            }
            return nil
        }
    }
    #endif

    internal static func downscaleLumaPlane(
        _ data: Data,
        srcWidth: Int,
        srcHeight: Int,
        srcStride: Int,
        dstWidth: Int,
        dstHeight: Int
    ) -> [UInt8]? {
        guard srcWidth > 0, srcHeight > 0, srcStride >= srcWidth, dstWidth > 0, dstHeight > 0 else {
            return nil
        }
        let requiredBytes = (srcHeight - 1) * srcStride + srcWidth
        guard data.count >= requiredBytes else {
            return nil
        }

        var output = [UInt8](repeating: 0, count: dstWidth * dstHeight)
        data.withUnsafeBytes { rawBuffer in
            guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }

            for dy in 0..<dstHeight {
                let syStart = (dy * srcHeight) / dstHeight
                let syEnd = max(syStart + 1, ((dy + 1) * srcHeight) / dstHeight)
                let dstRowOffset = dy * dstWidth

                for dx in 0..<dstWidth {
                    let sxStart = (dx * srcWidth) / dstWidth
                    let sxEnd = max(sxStart + 1, ((dx + 1) * srcWidth) / dstWidth)

                    var sum = 0
                    var count = 0
                    for sy in syStart..<min(syEnd, srcHeight) {
                        let rowBase = sy * srcStride
                        for sx in sxStart..<min(sxEnd, srcWidth) {
                            sum += Int(ptr[rowBase + sx])
                            count += 1
                        }
                    }
                    output[dstRowOffset + dx] = count > 0 ? UInt8(sum / count) : 0
                }
            }
        }
        return output
    }
}
