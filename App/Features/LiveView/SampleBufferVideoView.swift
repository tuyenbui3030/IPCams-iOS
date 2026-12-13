import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import IPCamsCore
import IPCamsMedia
import Observation
import SwiftUI
#if canImport(UIKit)
import QuartzCore
import UIKit
#endif

/// Observable bridge allowing SwiftUI overlays to trigger and observe `AVPictureInPictureController`.
@MainActor
@Observable
public final class PiPBridge {
    public internal(set) var isPiPSupported: Bool = false
    public internal(set) var isPiPActive: Bool = false
    public internal(set) var isPiPPossible: Bool = false

    fileprivate var startAction: (() -> Void)?
    fileprivate var stopAction: (() -> Void)?

    public init() {}

    public func togglePiP() {
        if isPiPActive {
            stopAction?()
        } else {
            startAction?()
        }
    }

    public func startPiP() {
        startAction?()
    }

    public func stopPiP() {
        stopAction?()
    }
}

#if canImport(UIKit)

/// `UIViewRepresentable` hosting an `AVSampleBufferDisplayLayer` (and fallback `UIImageView` for MJPEG/bitmap frames)
/// inside a pinch-to-zoom `UIScrollView` (up to 8x) with double-tap zoom, rotation, flip, aspect mode, and PiP.
public struct SampleBufferVideoView: UIViewRepresentable {
    public let controller: CameraSessionController
    public let transform: VideoTransform
    public let isActiveDisplay: Bool
    public let activeDecoderTier: DecoderTier
    public let snapshotImage: CGImage?
    public let pipBridge: PiPBridge?
    public let onSingleTap: (() -> Void)?
    public let onDoubleTap: (() -> Void)?
    public let onZoomScaleChanged: ((CGFloat) -> Void)?

    public init(
        controller: CameraSessionController,
        transform: VideoTransform,
        isActiveDisplay: Bool = true,
        activeDecoderTier: DecoderTier = .directSurface,
        snapshotImage: CGImage? = nil,
        pipBridge: PiPBridge? = nil,
        onSingleTap: (() -> Void)? = nil,
        onDoubleTap: (() -> Void)? = nil,
        onZoomScaleChanged: ((CGFloat) -> Void)? = nil
    ) {
        self.controller = controller
        self.transform = transform
        self.isActiveDisplay = isActiveDisplay
        self.activeDecoderTier = activeDecoderTier
        self.snapshotImage = snapshotImage
        self.pipBridge = pipBridge
        self.onSingleTap = onSingleTap
        self.onDoubleTap = onDoubleTap
        self.onZoomScaleChanged = onZoomScaleChanged
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> VideoViewportContainerView {
        let view = VideoViewportContainerView()
        context.coordinator.attach(to: view)
        view.configure(
            controller: controller,
            transform: transform,
            isActiveDisplay: isActiveDisplay,
            activeDecoderTier: activeDecoderTier,
            snapshotImage: snapshotImage
        )
        return view
    }

    public func updateUIView(_ uiView: VideoViewportContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.configure(
            controller: controller,
            transform: transform,
            isActiveDisplay: isActiveDisplay,
            activeDecoderTier: activeDecoderTier,
            snapshotImage: snapshotImage
        )
        context.coordinator.syncAfterViewUpdate()
    }

    public static func dismantleUIView(_ uiView: VideoViewportContainerView, coordinator: Coordinator) {
        uiView.scrollView.delegate = nil
        uiView.onSingleTap = nil
        uiView.onDoubleTapCustom = nil
        coordinator.teardownPiP()
        uiView.detachDisplayLayerIfOwned()
    }

    // MARK: - Coordinator

    @MainActor
    public final class Coordinator: NSObject,
        UIScrollViewDelegate,
        AVPictureInPictureControllerDelegate,
        AVPictureInPictureSampleBufferPlaybackDelegate
    {
        var parent: SampleBufferVideoView
        private weak var containerView: VideoViewportContainerView?
        private var pipController: AVPictureInPictureController?
        private var configuredLayerID: ObjectIdentifier?
        private var pipPossibleObservation: NSKeyValueObservation?
        private var pendingStartPiP: Bool = false

        init(parent: SampleBufferVideoView) {
            self.parent = parent
        }

        func attach(to view: VideoViewportContainerView) {
            self.containerView = view
            view.scrollView.delegate = self
            view.onSingleTap = { [weak self] in
                self?.parent.onSingleTap?()
            }
            view.onDoubleTapCustom = { [weak self] in
                self?.parent.onDoubleTap?()
            }
            syncBridgeWiring()
        }

        func syncAfterViewUpdate() {
            syncBridgeWiring()
            if !parent.isActiveDisplay && !(pipController?.isPictureInPictureActive ?? false) {
                teardownPiPController()
                return
            }
            if let pipController {
                // Tear down stale controller if stream switched between HLS and RTSP while PiP is inactive.
                let targetID = ObjectIdentifier(targetPiPLayer(for: parent.controller))
                if configuredLayerID != targetID && !pipController.isPictureInPictureActive {
                    teardownPiPController()
                }
            }
            syncBridgeState()
        }

        private func syncBridgeWiring() {
            parent.pipBridge?.isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()
            parent.pipBridge?.startAction = { [weak self] in
                self?.startPiP()
            }
            parent.pipBridge?.stopAction = { [weak self] in
                self?.stopPiP()
            }
        }

        private func targetPiPLayer(for controller: CameraSessionController) -> CALayer {
            let isHLS = parent.activeDecoderTier == .avPlayerHLS
                || controller.metrics.activeDecoderTier == .avPlayerHLS
                || controller.config.protocolMode == .httpVideo
            if isHLS, let playerLayer = containerView?.hlsPlayerLayer {
                return playerLayer
            }
            return controller.directRenderer.displayLayer
        }

        func startPiP() {
            guard parent.isActiveDisplay else { return }
            guard AVPictureInPictureController.isPictureInPictureSupported() else { return }

            if let existing = pipController {
                if existing.isPictureInPictureActive {
                    return
                }
                if existing.isPictureInPicturePossible {
                    pendingStartPiP = false
                    existing.startPictureInPicture()
                } else {
                    pendingStartPiP = true
                }
                return
            }

            let targetLayer = targetPiPLayer(for: parent.controller)
            let pip: AVPictureInPictureController
            if let playerLayer = targetLayer as? AVPlayerLayer {
                guard let playerPiP = AVPictureInPictureController(playerLayer: playerLayer) else {
                    return
                }
                pip = playerPiP
            } else {
                let contentSource = AVPictureInPictureController.ContentSource(
                    sampleBufferDisplayLayer: parent.controller.directRenderer.displayLayer,
                    playbackDelegate: self
                )
                pip = AVPictureInPictureController(contentSource: contentSource)
            }

            configuredLayerID = ObjectIdentifier(targetLayer)
            pip.delegate = self
            pip.canStartPictureInPictureAutomaticallyFromInline = false
            self.pipController = pip
            self.pendingStartPiP = true

            pipPossibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
                let possible = ctrl.isPictureInPicturePossible
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.parent.pipBridge?.isPiPPossible = possible
                    if possible && self.pendingStartPiP {
                        self.pendingStartPiP = false
                        self.pipController?.startPictureInPicture()
                    }
                }
            }
            syncBridgeState()
        }

        func stopPiP() {
            pendingStartPiP = false
            if let pipController, pipController.isPictureInPictureActive {
                pipController.stopPictureInPicture()
            } else {
                teardownPiPController()
            }
        }

        private func teardownPiPController() {
            let hadPiPController = pipController != nil
            pendingStartPiP = false
            pipPossibleObservation?.invalidate()
            pipPossibleObservation = nil
            pipController?.delegate = nil
            pipController = nil
            configuredLayerID = nil
            parent.pipBridge?.isPiPActive = false
            parent.pipBridge?.isPiPPossible = false
            if hadPiPController {
                parent.controller.setPiPActive(false)
            }
        }

        func teardownPiP() {
            teardownPiPController()
            parent.pipBridge?.startAction = nil
            parent.pipBridge?.stopAction = nil
        }

        private func syncBridgeState() {
            parent.pipBridge?.isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()
            parent.pipBridge?.isPiPActive = pipController?.isPictureInPictureActive ?? false
            parent.pipBridge?.isPiPPossible = pipController?.isPictureInPicturePossible ?? false
        }

        // MARK: UIScrollViewDelegate

        public func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            containerView?.zoomContentView
        }

        public func scrollViewDidEndZooming(
            _ scrollView: UIScrollView,
            with view: UIView?,
            atScale scale: CGFloat
        ) {
            parent.onZoomScaleChanged?(scale)
        }

        // MARK: AVPictureInPictureControllerDelegate

        public func pictureInPictureControllerDidStartPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            pendingStartPiP = false
            parent.pipBridge?.isPiPActive = true
            parent.controller.setPiPActive(true)
        }

        public func pictureInPictureControllerDidStopPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            teardownPiPController()
        }

        public func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            failedToStartPictureInPictureWithError error: Error
        ) {
            teardownPiPController()
        }

        // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

        public func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            setPlaying playing: Bool
        ) {
            if playing && parent.controller.connectionState == .idle {
                parent.controller.start()
            }
        }

        public func pictureInPictureControllerTimeRangeForPlayback(
            _ pictureInPictureController: AVPictureInPictureController
        ) -> CMTimeRange {
            CMTimeRange(start: .zero, duration: .positiveInfinity)
        }

        public func pictureInPictureControllerIsPlaybackPaused(
            _ pictureInPictureController: AVPictureInPictureController
        ) -> Bool {
            false
        }

        public func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            didTransitionToRenderSize newRenderSize: CMVideoDimensions
        ) {}

        public func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            skipByInterval skipInterval: CMTime,
            completion completionHandler: @escaping () -> Void
        ) {
            completionHandler()
        }
    }
}

/// Custom UIView hosting a 1x–8x UIScrollView, transformed display layer, and fallback MJPEG UIImageView.
@MainActor
public final class VideoViewportContainerView: UIView {
    public let scrollView = UIScrollView()
    public let zoomContentView = UIView()
    private let transformContainerView = UIView()
    private let fallbackImageView = UIImageView()
    fileprivate let hlsPlayerLayer = AVPlayerLayer()

    private weak var attachedDisplayLayer: AVSampleBufferDisplayLayer?
    private var currentTransform = VideoTransform()

    var onSingleTap: (() -> Void)?
    var onDoubleTapCustom: (() -> Void)?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupHierarchy()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupHierarchy()
    }

    private func setupHierarchy() {
        backgroundColor = .black
        clipsToBounds = true

        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 8.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .black
        addSubview(scrollView)

        zoomContentView.backgroundColor = .black
        scrollView.addSubview(zoomContentView)

        transformContainerView.backgroundColor = .black
        transformContainerView.clipsToBounds = true
        zoomContentView.addSubview(transformContainerView)

        fallbackImageView.backgroundColor = .black
        fallbackImageView.contentMode = .scaleAspectFit
        fallbackImageView.clipsToBounds = true
        fallbackImageView.isHidden = true
        transformContainerView.addSubview(fallbackImageView)

        hlsPlayerLayer.backgroundColor = UIColor.black.cgColor
        hlsPlayerLayer.videoGravity = .resizeAspect
        hlsPlayerLayer.isHidden = true
        transformContainerView.layer.addSublayer(hlsPlayerLayer)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)
    }

    public func configure(
        controller: CameraSessionController,
        transform: VideoTransform,
        isActiveDisplay: Bool,
        activeDecoderTier: DecoderTier? = nil,
        snapshotImage: CGImage? = nil
    ) {
        self.currentTransform = transform

        hlsPlayerLayer.videoGravity = transform.aspectFill ? .resizeAspectFill : .resizeAspect
        fallbackImageView.contentMode = transform.aspectFill ? .scaleAspectFill : .scaleAspectFit

        guard isActiveDisplay else {
            if hlsPlayerLayer.player != nil {
                hlsPlayerLayer.player = nil
            }
            hlsPlayerLayer.isHidden = true
            fallbackImageView.isHidden = true
            attachedDisplayLayer = nil
            applyVideoTransform()
            return
        }

        let displayLayer = controller.directRenderer.displayLayer
        displayLayer.videoGravity = transform.aspectFill ? .resizeAspectFill : .resizeAspect

        let effectiveTier = activeDecoderTier ?? controller.metrics.activeDecoderTier
        let isHLS = effectiveTier == .avPlayerHLS || controller.config.protocolMode == .httpVideo
        let isMJPEG = effectiveTier == .mjpegSoftware
            || controller.config.protocolMode == .mjpegPush
            || controller.config.protocolMode == .snapshotJPEG
        let mjpegCGImage = isMJPEG ? (snapshotImage ?? controller.latestSnapshotCGImage) : nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if attachedDisplayLayer !== displayLayer || displayLayer.superlayer !== transformContainerView.layer {
            attachedDisplayLayer = displayLayer
            transformContainerView.layer.insertSublayer(displayLayer, at: 0)
            displayLayer.frame = transformContainerView.bounds
        }

        if isHLS {
            if hlsPlayerLayer.player !== controller.hlsAdapter.player {
                hlsPlayerLayer.player = controller.hlsAdapter.player
            }
            hlsPlayerLayer.isHidden = false
            fallbackImageView.isHidden = true
            displayLayer.isHidden = true
        } else {
            if hlsPlayerLayer.player != nil {
                hlsPlayerLayer.player = nil
            }
            hlsPlayerLayer.isHidden = true
            if let cgImage = mjpegCGImage {
                fallbackImageView.image = UIImage(cgImage: cgImage)
                fallbackImageView.isHidden = false
                displayLayer.isHidden = true
            } else {
                fallbackImageView.isHidden = true
                displayLayer.isHidden = false
                displayLayer.frame = transformContainerView.bounds
            }
        }

        CATransaction.commit()

        applyVideoTransform()
    }

    public func detachDisplayLayerIfOwned() {
        hlsPlayerLayer.player = nil
        guard let layer = attachedDisplayLayer, layer.superlayer === transformContainerView.layer else {
            return
        }
        layer.removeFromSuperlayer()
        attachedDisplayLayer = nil
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds

        if scrollView.zoomScale == 1.0 {
            scrollView.contentSize = bounds.size
            zoomContentView.frame = bounds
        } else if zoomContentView.bounds.size != bounds.size {
            let currentScale = scrollView.zoomScale
            scrollView.zoomScale = 1.0
            zoomContentView.frame = bounds
            scrollView.contentSize = bounds.size
            scrollView.zoomScale = currentScale
        }

        applyVideoTransform()
    }

    private func applyVideoTransform() {
        let hostSize = zoomContentView.bounds.size
        guard hostSize.width > 0, hostSize.height > 0 else { return }

        let normalizedDeg = VideoTransform.normalizedRotation(currentTransform.rotationDegrees)
        let isQuarterTurn = normalizedDeg == 90 || normalizedDeg == 270
        let baseSize = isQuarterTurn
            ? CGSize(width: hostSize.height, height: hostSize.width)
            : hostSize

        transformContainerView.transform = .identity
        transformContainerView.bounds = CGRect(origin: .zero, size: baseSize)
        transformContainerView.center = CGPoint(x: hostSize.width * 0.5, y: hostSize.height * 0.5)

        var affine = CGAffineTransform.identity
        if normalizedDeg != 0 {
            let radians = CGFloat(normalizedDeg) * .pi / 180.0
            affine = affine.rotated(by: radians)
        }
        let scaleX: CGFloat = currentTransform.flipHorizontal ? -1.0 : 1.0
        let scaleY: CGFloat = currentTransform.flipVertical ? -1.0 : 1.0
        if scaleX != 1.0 || scaleY != 1.0 {
            affine = affine.scaledBy(x: scaleX, y: scaleY)
        }
        transformContainerView.transform = affine

        fallbackImageView.frame = transformContainerView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hlsPlayerLayer.frame = transformContainerView.bounds
        if let layer = attachedDisplayLayer, layer.superlayer === transformContainerView.layer {
            layer.frame = transformContainerView.bounds
        }
        CATransaction.commit()
    }

    @objc private func handleSingleTap() {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        if let onDoubleTapCustom {
            onDoubleTapCustom()
            return
        }
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = recognizer.location(in: zoomContentView)
            let targetScale: CGFloat = 3.0
            let width = scrollView.bounds.width / targetScale
            let height = scrollView.bounds.height / targetScale
            let zoomRect = CGRect(
                x: point.x - width * 0.5,
                y: point.y - height * 0.5,
                width: width,
                height: height
            )
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }
}

#else

public struct SampleBufferVideoView: View {
    public let controller: CameraSessionController
    public let transform: VideoTransform
    public let isActiveDisplay: Bool
    public let activeDecoderTier: DecoderTier
    public let snapshotImage: CGImage?
    public let pipBridge: PiPBridge?
    public let onSingleTap: (() -> Void)?
    public let onDoubleTap: (() -> Void)?
    public let onZoomScaleChanged: ((CGFloat) -> Void)?

    public init(
        controller: CameraSessionController,
        transform: VideoTransform,
        isActiveDisplay: Bool = true,
        activeDecoderTier: DecoderTier = .directSurface,
        snapshotImage: CGImage? = nil,
        pipBridge: PiPBridge? = nil,
        onSingleTap: (() -> Void)? = nil,
        onDoubleTap: (() -> Void)? = nil,
        onZoomScaleChanged: ((CGFloat) -> Void)? = nil
    ) {
        self.controller = controller
        self.transform = transform
        self.isActiveDisplay = isActiveDisplay
        self.activeDecoderTier = activeDecoderTier
        self.snapshotImage = snapshotImage
        self.pipBridge = pipBridge
        self.onSingleTap = onSingleTap
        self.onDoubleTap = onDoubleTap
        self.onZoomScaleChanged = onZoomScaleChanged
    }

    public var body: some View {
        Color.black
            .overlay {
                Text(controller.config.name)
                    .foregroundStyle(.secondary)
            }
            .onTapGesture {
                onSingleTap?()
            }
    }
}

#endif
