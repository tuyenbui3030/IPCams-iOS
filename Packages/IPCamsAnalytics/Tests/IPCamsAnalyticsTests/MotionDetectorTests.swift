import Foundation
import IPCamsCore
import IPCamsMedia
import XCTest
@testable import IPCamsAnalytics

final class MotionDetectorTests: XCTestCase {
    private let cameraID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    func test16x9HexBitmaskRoundTripAndMasking() async {
        // Default mask has all 144 cells enabled (36 'F' hex chars).
        var mask = MotionGridMask()
        XCTAssertEqual(mask.hexString, MotionSettings.allEnabledGridMaskHex)
        XCTAssertEqual(mask.hexString.count, 36)
        XCTAssertEqual(mask.activeCellCount, 144)

        // Toggle specific cells and round-trip through MotionSettings.
        mask.setEnabled(false, column: 0, row: 0)
        mask.setEnabled(false, column: 15, row: 8)
        let settings = mask.applying(to: MotionSettings(enabled: true, sensitivity: 0.6))
        XCTAssertEqual(settings.gridMaskHex, mask.hexString)
        XCTAssertFalse(settings.isCellEnabled(column: 0, row: 0))
        XCTAssertFalse(settings.isCellEnabled(column: 15, row: 8))
        XCTAssertTrue(settings.isCellEnabled(column: 4, row: 2))

        let decodedMask = MotionGridMask(settings: settings)
        XCTAssertEqual(decodedMask, mask)

        // Enable ONLY cell (col: 4, row: 2); motion outside it must be ignored.
        let singleZoneMask = MotionGridMask.allDisabled.settingEnabled(true, column: 4, row: 2)
        let detector = MotionDetector(
            configuration: MotionDetectorConfiguration(
                warmupDuration: 3.0,
                networkGapResetSeconds: 10.0,
                minAnalysisInterval: 0.5,
                debounceWindowSeconds: 30.0,
                sensitivity: 0.6,
                mask: singleZoneMask
            )
        )

        let baseline = makeLumaFrame(offsetSeconds: 0.0, fill: 20)
        let baselineResult = await detector.process(frame: baseline)
        XCTAssertNil(baselineResult)

        // Motion in disabled cell (col: 0, row: 0) after warmup -> ignored.
        let outsideMotion1 = makeFrameWithBrightCell(offsetSeconds: 3.5, col: 0, row: 0)
        let outsideMotion2 = makeFrameWithBrightCell(offsetSeconds: 4.1, col: 0, row: 0)
        let outsideResult1 = await detector.process(frame: outsideMotion1)
        XCTAssertNil(outsideResult1)
        let outsideResult2 = await detector.process(frame: outsideMotion2)
        XCTAssertNil(outsideResult2)
        let stateAfterOutside = await detector.state
        XCTAssertEqual(stateAfterOutside, .idle)

        // Motion in enabled cell (col: 4, row: 2) -> buffered then confirmed.
        let insideMotion1 = makeFrameWithBrightCell(offsetSeconds: 5.0, col: 4, row: 2)
        let insideMotion2 = makeFrameWithBrightCell(offsetSeconds: 5.6, col: 4, row: 2)
        let insideResult1 = await detector.process(frame: insideMotion1)
        XCTAssertNil(insideResult1)
        let stateWaiting = await detector.state
        XCTAssertEqual(stateWaiting, .waitingToRepeat)

        let confirmed = await detector.process(frame: insideMotion2)
        XCTAssertNotNil(confirmed)
        XCTAssertEqual(confirmed?.activeCells.activeCellCount, 1)
        XCTAssertTrue(confirmed?.activeCells.isEnabled(column: 4, row: 2) ?? false)
    }

    func testLayer1WarmupAndNetworkGapReset() async {
        let detector = MotionDetector(
            configuration: MotionDetectorConfiguration(
                warmupDuration: 3.0,
                networkGapResetSeconds: 10.0,
                minAnalysisInterval: 0.5,
                debounceWindowSeconds: 30.0,
                sensitivity: 0.5
            )
        )

        // Warmup frames (0.0s .. 2.5s): even drastic luma jumps must be suppressed.
        let warmup0 = await detector.process(frame: makeLumaFrame(offsetSeconds: 0.0, fill: 10))
        XCTAssertNil(warmup0)
        let warmup1 = await detector.process(frame: makeLumaFrame(offsetSeconds: 1.0, fill: 220))
        XCTAssertNil(warmup1)
        let warmup2 = await detector.process(frame: makeLumaFrame(offsetSeconds: 2.5, fill: 220))
        XCTAssertNil(warmup2)
        let warmupState = await detector.state
        XCTAssertEqual(warmupState, .warmup)

        // Post-warmup steady frame matches settled exposure -> no alert.
        let postWarmup = await detector.process(frame: makeLumaFrame(offsetSeconds: 3.5, fill: 220))
        XCTAssertNil(postWarmup)
        let idleState = await detector.state
        XCTAssertEqual(idleState, .idle)

        // Trigger first motion hit at t = 4.5s -> enters waitingToRepeat.
        let firstHit = await detector.process(frame: makeFrameWithBrightCell(offsetSeconds: 4.5, col: 3, row: 3, background: 220, foreground: 20))
        XCTAssertNil(firstHit)
        let waitingState = await detector.state
        XCTAssertEqual(waitingState, .waitingToRepeat)

        // Simulate > 10.0s network gap (next frame arrives at t = 15.0s, delta = 10.5s).
        // Must clear pending motion and re-enter 3.0s warmup (15.0s .. 18.0s).
        let gapResetHit = await detector.process(frame: makeFrameWithBrightCell(offsetSeconds: 15.0, col: 3, row: 3, background: 220, foreground: 20))
        XCTAssertNil(gapResetHit)
        let postGapState = await detector.state
        XCTAssertEqual(postGapState, .warmup)

        // Still inside post-gap 3s warmup at t = 16.5s -> suppressed.
        let midPostGapWarmup = await detector.process(frame: makeLumaFrame(offsetSeconds: 16.5, fill: 30))
        XCTAssertNil(midPostGapWarmup)
        let stillWarmup = await detector.state
        XCTAssertEqual(stillWarmup, .warmup)

        // After post-gap warmup (t >= 18.0s), detector returns to normal operation.
        let postGapIdle = await detector.process(frame: makeLumaFrame(offsetSeconds: 18.5, fill: 30))
        XCTAssertNil(postGapIdle)
        let recoveredState = await detector.state
        XCTAssertEqual(recoveredState, .idle)
    }

    func testLayer2TwoHertzThrottling() async {
        let detector = MotionDetector(
            configuration: MotionDetectorConfiguration(
                warmupDuration: 3.0,
                networkGapResetSeconds: 10.0,
                minAnalysisInterval: 0.5,
                debounceWindowSeconds: 30.0,
                sensitivity: 0.5
            )
        )

        // Baseline at 0.0s and post-warmup baseline at 3.5s.
        let baseline0 = await detector.process(frame: makeLumaFrame(offsetSeconds: 0.0, fill: 20))
        XCTAssertNil(baseline0)
        let baseline1 = await detector.process(frame: makeLumaFrame(offsetSeconds: 3.5, fill: 20))
        XCTAssertNil(baseline1)

        // First motion at t = 4.0s -> processed (0.5s after 3.5s) -> waitingToRepeat.
        let hit1 = makeFrameWithBrightCell(offsetSeconds: 4.0, col: 5, row: 4)
        let hit1Result = await detector.process(frame: hit1)
        XCTAssertNil(hit1Result)

        // Frame at t = 4.25s (< 0.5s after 4.0s) -> throttled by Layer 2, must NOT confirm!
        let throttled = makeFrameWithBrightCell(offsetSeconds: 4.25, col: 5, row: 4)
        let throttledResult = await detector.process(frame: throttled)
        XCTAssertNil(throttledResult)
        let stillWaiting = await detector.state
        XCTAssertEqual(stillWaiting, .waitingToRepeat)

        // Frame at t = 4.55s (>= 0.5s after 4.0s) -> processed -> confirms!
        let hit2 = makeFrameWithBrightCell(offsetSeconds: 4.55, col: 5, row: 4)
        let result = await detector.process(frame: hit2)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.firstFrame.timestamp, hit1.timestamp)
    }

    func testLayer3TwoFrameDebounceCarriesFirstFrameAndExpiresAfter30Seconds() async {
        let detector = MotionDetector(
            configuration: MotionDetectorConfiguration(
                warmupDuration: 3.0,
                networkGapResetSeconds: 10.0,
                minAnalysisInterval: 0.5,
                debounceWindowSeconds: 30.0,
                sensitivity: 0.5
            )
        )

        let warmupBaseline = await detector.process(frame: makeLumaFrame(offsetSeconds: 0.0, fill: 15))
        XCTAssertNil(warmupBaseline)
        let settledBaseline = await detector.process(frame: makeLumaFrame(offsetSeconds: 3.5, fill: 15))
        XCTAssertNil(settledBaseline)

        // First motion hit at t = 4.0s (captured right as object entered).
        let firstEnteringFrame = makeFrameWithBrightCell(offsetSeconds: 4.0, col: 2, row: 1)
        let firstEnteringResult = await detector.process(frame: firstEnteringFrame)
        XCTAssertNil(firstEnteringResult)
        let waitingState = await detector.state
        XCTAssertEqual(waitingState, .waitingToRepeat)

        // Keep stream alive with calm frames every 5s (< 10s gap) up to t = 34.0s.
        let calm9 = await detector.process(frame: makeLumaFrame(offsetSeconds: 9.0, fill: 15))
        XCTAssertNil(calm9)
        let calm14 = await detector.process(frame: makeLumaFrame(offsetSeconds: 14.0, fill: 15))
        XCTAssertNil(calm14)
        let calm19 = await detector.process(frame: makeLumaFrame(offsetSeconds: 19.0, fill: 15))
        XCTAssertNil(calm19)
        let calm24 = await detector.process(frame: makeLumaFrame(offsetSeconds: 24.0, fill: 15))
        XCTAssertNil(calm24)
        let calm29 = await detector.process(frame: makeLumaFrame(offsetSeconds: 29.0, fill: 15))
        XCTAssertNil(calm29)

        // At t = 34.5s (30.5s after 4.0s > 30.0s debounce window), the old buffered frame MUST be discarded.
        // This motion frame becomes a fresh first hit rather than confirming against t = 4.0s!
        let newEnteringFrame = makeFrameWithBrightCell(offsetSeconds: 34.5, col: 10, row: 6)
        let newEnteringResult = await detector.process(frame: newEnteringFrame)
        XCTAssertNil(newEnteringResult)
        let reWaitingState = await detector.state
        XCTAssertEqual(reWaitingState, .waitingToRepeat)

        // Confirm within 30s at t = 35.2s -> must carry `newEnteringFrame` (t = 34.5s), NOT t = 4.0s!
        let confirmFrame = makeFrameWithBrightCell(offsetSeconds: 35.2, col: 10, row: 6)
        let confirmed = await detector.process(frame: confirmFrame)
        XCTAssertNotNil(confirmed)
        XCTAssertEqual(confirmed?.firstFrame.timestamp, newEnteringFrame.timestamp)
        XCTAssertEqual(confirmed?.confirmationFrame.timestamp, confirmFrame.timestamp)
    }

    func testLayer4MotionROICalculation() async {
        let detector = MotionDetector(
            configuration: MotionDetectorConfiguration(
                warmupDuration: 3.0,
                networkGapResetSeconds: 10.0,
                minAnalysisInterval: 0.5,
                debounceWindowSeconds: 30.0,
                sensitivity: 0.5
            )
        )

        let warmupBaseline = await detector.process(frame: makeLumaFrame(offsetSeconds: 0.0, fill: 10))
        XCTAssertNil(warmupBaseline)
        let settledBaseline = await detector.process(frame: makeLumaFrame(offsetSeconds: 3.5, fill: 10))
        XCTAssertNil(settledBaseline)

        // Motion spans cells (col: 4, row: 2) through (col: 7, row: 4) -> 4 cols x 3 rows.
        let frame1 = makeFrameWithBrightRect(
            offsetSeconds: 4.0,
            cols: 4...7,
            rows: 2...4
        )
        let frame2 = makeFrameWithBrightRect(
            offsetSeconds: 4.6,
            cols: 4...7,
            rows: 2...4
        )

        let firstHitResult = await detector.process(frame: frame1)
        XCTAssertNil(firstHitResult)
        let result = await detector.process(frame: frame2)
        XCTAssertNotNil(result)

        guard let roi = result?.roiNormalized else {
            return XCTFail("Expected non-nil ROI")
        }

        XCTAssertEqual(roi.x, 4.0 / 16.0, accuracy: 0.0001)
        XCTAssertEqual(roi.y, 2.0 / 9.0, accuracy: 0.0001)
        XCTAssertEqual(roi.width, 4.0 / 16.0, accuracy: 0.0001)
        XCTAssertEqual(roi.height, 3.0 / 9.0, accuracy: 0.0001)
    }

    // MARK: - Helpers

    private func makeLumaFrame(offsetSeconds: TimeInterval, fill: UInt8) -> DecodedVideoFrame {
        let width = 160
        let height = 90
        let data = Data(repeating: fill, count: width * height)
        return DecodedVideoFrame(
            cameraID: cameraID,
            timestamp: offsetSeconds,
            receivedAt: baseDate.addingTimeInterval(offsetSeconds),
            width: width,
            height: height,
            lumaPlane: data,
            lumaStride: width
        )
    }

    private func makeFrameWithBrightCell(
        offsetSeconds: TimeInterval,
        col: Int,
        row: Int,
        background: UInt8 = 20,
        foreground: UInt8 = 220
    ) -> DecodedVideoFrame {
        makeFrameWithBrightRect(
            offsetSeconds: offsetSeconds,
            cols: col...col,
            rows: row...row,
            background: background,
            foreground: foreground
        )
    }

    private func makeFrameWithBrightRect(
        offsetSeconds: TimeInterval,
        cols: ClosedRange<Int>,
        rows: ClosedRange<Int>,
        background: UInt8 = 20,
        foreground: UInt8 = 220
    ) -> DecodedVideoFrame {
        let width = 160
        let height = 90
        var pixels = [UInt8](repeating: background, count: width * height)
        let xStart = cols.lowerBound * 10
        let xEnd = (cols.upperBound + 1) * 10
        let yStart = rows.lowerBound * 10
        let yEnd = (rows.upperBound + 1) * 10

        for y in yStart..<yEnd {
            for x in xStart..<xEnd {
                pixels[y * width + x] = foreground
            }
        }

        return DecodedVideoFrame(
            cameraID: cameraID,
            timestamp: offsetSeconds,
            receivedAt: baseDate.addingTimeInterval(offsetSeconds),
            width: width,
            height: height,
            lumaPlane: Data(pixels),
            lumaStride: width
        )
    }
}
