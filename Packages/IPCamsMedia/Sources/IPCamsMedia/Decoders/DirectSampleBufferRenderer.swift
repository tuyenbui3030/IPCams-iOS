import AVFoundation
import CoreMedia
import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

private final class ObserverTokenRegistry: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var tokens: [NSObjectProtocol] = []

    func append(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func append(contentsOf newTokens: [NSObjectProtocol]) {
        lock.lock()
        tokens.append(contentsOf: newTokens)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// Tier 1 Zero-Copy GPU Video Renderer backed by `AVSampleBufferDisplayLayer`.
///
/// Features:
/// - Keyframe Gate (waits for first IDR keyframe before feeding decoder)
/// - `streamEpoch` generation guard (rejects stale packets after reconnect)
/// - Parameter-set change detector (`ParameterSetTracker`) for seamless Sub <-> Main switches
/// - Automatic `.failed` / `AVSampleBufferDisplayLayerFailedToDecode` and foreground flush recovery
@MainActor
public final class DirectSampleBufferRenderer {
    public let displayLayer: AVSampleBufferDisplayLayer

    private var formatDescription: CMVideoFormatDescription?
    private var parameterTracker = ParameterSetTracker()
    private var currentEpoch: UInt64 = 0
    private var waitingForIDR: Bool = true
    private var isInBackground: Bool = false
    private var isPiPActive: Bool = false

    private let observerRegistry = ObserverTokenRegistry()

    public var onFrameEnqueued: (@Sendable (TimeInterval) -> Void)?
    public var onDecoderFailure: (@Sendable (Error?) -> Void)?

    public init(displayLayer: AVSampleBufferDisplayLayer = AVSampleBufferDisplayLayer()) {
        self.displayLayer = displayLayer
        self.displayLayer.videoGravity = .resizeAspect
        configureTimebase()
        installNotifications()
    }

    deinit {
        observerRegistry.removeAll()
    }

    public func setPiPActive(_ active: Bool) {
        isPiPActive = active
    }

    public func setInBackground(_ background: Bool) {
        isInBackground = background
        if !background {
            recoverFromFailureOrBackground()
        }
    }

    public func reset(streamEpoch: UInt64? = nil) {
        if let streamEpoch {
            currentEpoch = streamEpoch
        }
        formatDescription = nil
        parameterTracker.reset()
        waitingForIDR = true
        flushDisplayLayer(removingImage: true)
    }

    /// Feeds an encoded video packet directly to `AVSampleBufferDisplayLayer` (zero CPU pixel copy).
    /// Returns `true` if a sample buffer was enqueued for GPU rendering.
    @discardableResult
    public func render(_ packet: EncodedMediaPacket) -> Bool {
        guard packet.codec == .h264 || packet.codec == .h265 else {
            return false
        }

        // Guard against background GPU submission unless PiP is actively running.
        if isInBackground && !isPiPActive {
            return false
        }
        #if canImport(UIKit)
        if UIApplication.shared.applicationState == .background && !isPiPActive {
            return false
        }
        #endif

        // Stream epoch guard
        if packet.streamEpoch != currentEpoch {
            if packet.streamEpoch > currentEpoch {
                currentEpoch = packet.streamEpoch
                formatDescription = nil
                parameterTracker.reset()
                waitingForIDR = true
                flushDisplayLayer(removingImage: true)
            } else {
                return false
            }
        }

        // Recover automatically if layer entered `.failed`
        if displayLayer.status == .failed || displayLayer.sampleBufferRenderer.status == .failed {
            let err = displayLayer.error ?? displayLayer.sampleBufferRenderer.error
            recoverFromFailureOrBackground()
            onDecoderFailure?(err)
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

        // Keyframe gate: wait for first IDR after init, flush, or recovery.
        if waitingForIDR {
            guard isKeyFrame else {
                return false
            }
        }

        // Re-initialize CMVideoFormatDescription if parameter sets changed (Sub <-> Main or resolution change).
        if parameterTracker.updateIfNeeded(with: prepared.parameterSets) || formatDescription == nil {
            guard prepared.parameterSets.isCompleteForFormatDescription else {
                return false
            }
            do {
                formatDescription = try NALFormatConverter.makeFormatDescription(from: prepared.parameterSets)
            } catch {
                onDecoderFailure?(error)
                return false
            }
        }

        guard let formatDescription, !prepared.lengthPrefixedData.isEmpty else {
            return false
        }

        do {
            let sampleBuffer = try NALFormatConverter.makeSampleBuffer(
                lengthPrefixedData: prepared.lengthPrefixedData,
                formatDescription: formatDescription,
                pts: packet.pts,
                dts: packet.dts,
                isSync: isKeyFrame
            )
            attachDisplayImmediately(sampleBuffer)

            let renderer = displayLayer.sampleBufferRenderer
            if renderer.isReadyForMoreMediaData {
                renderer.enqueue(sampleBuffer)
                waitingForIDR = false
                onFrameEnqueued?(packet.pts)
                return true
            } else {
                // Drop non-keyframes when renderer queue is saturated; flush on IDR to stay live.
                if isKeyFrame {
                    renderer.flush(removingDisplayedImage: false)
                    renderer.enqueue(sampleBuffer)
                    waitingForIDR = false
                    onFrameEnqueued?(packet.pts)
                    return true
                }
                return false
            }
        } catch {
            recoverFromFailureOrBackground()
            onDecoderFailure?(error)
            return false
        }
    }

    public func recoverFromFailureOrBackground() {
        flushDisplayLayer(removingImage: true)
        waitingForIDR = true
        configureTimebase()
    }

    // MARK: - Private

    private func flushDisplayLayer(removingImage: Bool) {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: removingImage)
        if removingImage {
            displayLayer.flushAndRemoveImage()
        } else {
            displayLayer.flush()
        }
    }

    private func configureTimebase() {
        var timebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if status == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
    }

    private func attachDisplayImmediately(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0,
              let rawDict = CFArrayGetValueAtIndex(attachments, 0) else {
            return
        }
        let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
        CFDictionarySetValue(
            dict,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }

    private func installNotifications() {
        let center = NotificationCenter.default
        let failToken = center.addObserver(
            forName: .AVSampleBufferDisplayLayerFailedToDecode,
            object: displayLayer,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.recoverFromFailureOrBackground()
                self.onDecoderFailure?(err)
            }
        }
        observerRegistry.append(failToken)

        #if canImport(UIKit)
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isInBackground = true
            }
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setInBackground(false)
            }
        }
        observerRegistry.append(contentsOf: [bgToken, fgToken])
        #endif
    }
}
