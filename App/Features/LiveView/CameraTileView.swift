import IPCamsCore
import IPCamsMedia
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Renders a single camera tile in the live grid with a lightweight status header
/// and a lazily mounted controls HUD (only mounted when the user taps the tile).
public struct CameraTileView: View {
    public let camera: CameraConfig
    public let controller: CameraSessionController
    public let container: AppContainer
    public let isActiveDisplay: Bool
    public let overrideAspectFill: Bool?
    public let onOpenFullscreen: () -> Void

    private static let isDemoScreenshotMode = ProcessInfo.processInfo.arguments.contains("--demo-screenshot")

    @State private var showControls = false
    @State private var showStats = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var pipBridge = PiPBridge()
    #if canImport(UIKit)
    @State private var snapshotImageToShare: UIImage?
    @State private var showShareSheet = false
    #endif

    public init(
        camera: CameraConfig,
        controller: CameraSessionController,
        container: AppContainer,
        isActiveDisplay: Bool = true,
        overrideAspectFill: Bool? = nil,
        onOpenFullscreen: @escaping () -> Void
    ) {
        self.camera = camera
        self.controller = controller
        self.container = container
        self.isActiveDisplay = isActiveDisplay
        self.overrideAspectFill = overrideAspectFill
        self.onOpenFullscreen = onOpenFullscreen
    }

    private var effectiveTransform: VideoTransform {
        guard let overrideAspectFill else { return camera.transform }
        var copy = camera.transform
        copy.aspectFill = overrideAspectFill
        return copy
    }

    public var body: some View {
        ZStack {
            Color.black

            SampleBufferVideoView(
                controller: controller,
                transform: effectiveTransform,
                isActiveDisplay: isActiveDisplay,
                activeDecoderTier: controller.metrics.activeDecoderTier,
                snapshotImage: controller.latestSnapshotCGImage,
                pipBridge: pipBridge,
                onSingleTap: {
                    toggleControls()
                },
                onDoubleTap: {
                    onOpenFullscreen()
                },
                onZoomScaleChanged: { scale in
                    container.sessionManager.updateZoomScale(scale, for: camera.id)
                }
            )

            if Self.isDemoScreenshotMode {
                DemoSimulatedFeedCanvas(
                    cameraName: camera.name,
                    aspectFill: effectiveTransform.aspectFill
                )
                .allowsHitTesting(false)
            }

            // Lightweight bottom-left status pill (never collides with top-left OSD timestamps; hidden while HUD is open)
            if !showControls {
                VStack {
                    Spacer()
                    HStack {
                        minimalStatusHeader
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 5)
                    .padding(.bottom, 4)
                }
                .allowsHitTesting(false)
            }

            // Offline / Connecting state pill when no fresh frame is present
            if !Self.isDemoScreenshotMode && !controller.metrics.isFresh {
                connectionOverlayBadge
            }

            // LAZY CONTROLS OVERLAY: mounted ONLY after user taps the tile
            if showControls {
                lazyControlsHUD
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .stroke(
                    controller.isRecording ? Color.red.opacity(0.75) : Color.white.opacity(0.10),
                    lineWidth: controller.isRecording ? 1.5 : 1
                )
        )
        #if canImport(UIKit)
        .sheet(isPresented: $showShareSheet) {
            if let snapshotImageToShare {
                ActivityShareSheet(items: [snapshotImageToShare])
            }
        }
        #endif
        .onAppear {
            if controller.connectionState == .idle {
                container.sessionManager.startSession(
                    for: camera,
                    gridTileCount: container.sessionManager.gridTileCountByCamera[camera.id] ?? 1
                )
            }
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hideControlsTask = nil
            showControls = false
        }
    }

    // MARK: - Minimal Status Header

    private var minimalStatusHeader: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6, height: 6)

            Text(camera.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)

            if controller.isRecording {
                HStack(spacing: 3) {
                    Circle()
                        .fill(.red)
                        .frame(width: 5, height: 5)
                    Text("REC")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(Color.red.opacity(0.82), in: Capsule())
            }

            if let battery = camera.batteryPercent {
                HStack(spacing: 2) {
                    Image(systemName: batteryIconName(for: battery))
                        .font(.system(size: 8))
                    Text("\(battery)%")
                        .font(.system(size: 8, weight: .medium, design: .monospaced))
                }
                .foregroundStyle(battery <= 20 ? .red : .white.opacity(0.9))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.black.opacity(0.62), in: Capsule())
    }

    private var connectionOverlayBadge: some View {
        Group {
            switch controller.connectionState {
            case .connecting:
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .padding(8)
                    .background(.black.opacity(0.55), in: Circle())
                    .allowsHitTesting(false)
            case .reconnecting:
                VStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    if let errorMessage = controller.lastErrorMessage, !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                .allowsHitTesting(false)
            case .failed(let message):
                VStack(spacing: 6) {
                    Image(systemName: "video.slash.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Button {
                        controller.reconnect()
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.18), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
            case .idle, .live:
                EmptyView()
            }
        }
    }

    // MARK: - Lazy Controls HUD

    private var lazyControlsHUD: some View {
        VStack(spacing: 6) {
            Spacer()

            if showStats {
                HStack(spacing: 8) {
                    Text(String(format: "%.1f fps", controller.metrics.fpsRendered))
                    Text(String(format: "%.0f kbps", controller.metrics.bitrateKbps))
                    Text(controller.activeStreamProfile == .sub ? "SUB" : "MAIN")
                    Text(tierLabel(controller.metrics.activeDecoderTier))
                }
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.72), in: Capsule())
            }

            HStack(spacing: 10) {
                if camera.ptz.supported {
                    Button {
                        resetAutoHideTimer()
                        onOpenFullscreen()
                    } label: {
                        Image(systemName: "dpad.fill")
                    }
                }

                Button {
                    resetAutoHideTimer()
                    controller.setAudioMuted(!controller.isAudioMuted)
                } label: {
                    Image(systemName: controller.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }

                Button {
                    resetAutoHideTimer()
                    captureSnapshot()
                } label: {
                    Image(systemName: "camera.fill")
                }

                Button {
                    resetAutoHideTimer()
                    Task {
                        if controller.isRecording {
                            _ = await controller.stopRecording()
                        } else {
                            try? await controller.startRecording()
                        }
                    }
                } label: {
                    Image(systemName: controller.isRecording ? "stop.circle.fill" : "record.circle")
                        .foregroundStyle(controller.isRecording ? Color.red : Color.white)
                }

                if pipBridge.isPiPSupported {
                    Button {
                        resetAutoHideTimer()
                        pipBridge.togglePiP()
                    } label: {
                        Image(systemName: pipBridge.isPiPActive ? "pip.exit" : "pip.enter")
                    }
                }

                Button {
                    resetAutoHideTimer()
                    showStats.toggle()
                } label: {
                    Image(systemName: "chart.bar.xaxis")
                        .foregroundStyle(showStats ? Color.accentColor : Color.white)
                }

                if !controller.metrics.isFresh {
                    Button {
                        resetAutoHideTimer()
                        controller.reconnect()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Retry")
                }

                Button {
                    hideControlsTask?.cancel()
                    showControls = false
                    onOpenFullscreen()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Material.ultraThinMaterial.opacity(0.95), in: Capsule())
            .environment(\.colorScheme, .dark)
        }
        .padding(8)
    }

    // MARK: - Helpers

    private var statusDotColor: Color {
        if Self.isDemoScreenshotMode || controller.metrics.isFresh {
            return Color(red: 0.13, green: 0.77, blue: 0.37)
        }
        switch controller.connectionState {
        case .connecting, .reconnecting:
            return .orange
        case .idle, .live, .failed:
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.18)) {
            showControls.toggle()
        }
        if showControls {
            resetAutoHideTimer()
        } else {
            hideControlsTask?.cancel()
        }
    }

    private func resetAutoHideTimer() {
        hideControlsTask?.cancel()
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                showControls = false
            }
        }
    }

    private func captureSnapshot() {
        #if canImport(UIKit)
        if let cgImage = controller.latestSnapshotCGImage {
            snapshotImageToShare = UIImage(cgImage: cgImage)
            showShareSheet = true
            return
        }
        Task {
            if let image = await SnapshotCapturer.capture(camera: camera, controller: controller, container: container) {
                snapshotImageToShare = image
                showShareSheet = true
            }
        }
        #endif
    }

    private func batteryIconName(for percent: Int) -> String {
        switch percent {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    private func tierLabel(_ tier: DecoderTier) -> String {
        switch tier {
        case .directSurface: return "T1-GPU"
        case .videoToolboxPixelBuffer: return "T2-VT"
        case .mjpegSoftware: return "T3-JPEG"
        case .avPlayerHLS: return "T3-HLS"
        case .softwareBridge: return "T3-SW"
        }
    }
}

private struct DemoSimulatedFeedCanvas: View {
    let cameraName: String
    let aspectFill: Bool

    var body: some View {
        let hueOffset = Double(abs(cameraName.hashValue) % 5) * 0.04
        let topColor = Color(red: 0.10 + hueOffset, green: 0.15 + hueOffset, blue: 0.22)
        let bottomColor = Color(red: 0.05, green: 0.07, blue: 0.10)

        GeometryReader { geo in
            ZStack {
                Color.black
                ZStack(alignment: .topLeading) {
                    LinearGradient(
                        colors: [topColor, bottomColor],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    Canvas { context, size in
                        let horizonY = size.height * 0.44
                        let vanishX = size.width * 0.52

                        var horizon = Path()
                        horizon.move(to: CGPoint(x: 0, y: horizonY))
                        horizon.addLine(to: CGPoint(x: size.width, y: horizonY))
                        context.stroke(horizon, with: .color(.white.opacity(0.14)), lineWidth: 1)

                        let floorTargets: [CGFloat] = [-0.25, 0.1, 0.5, 0.9, 1.25]
                        for ratio in floorTargets {
                            var ray = Path()
                            ray.move(to: CGPoint(x: vanishX, y: horizonY))
                            ray.addLine(to: CGPoint(x: size.width * ratio, y: size.height))
                            context.stroke(ray, with: .color(.white.opacity(0.08)), lineWidth: 1)
                        }

                        let structureRect = CGRect(
                            x: size.width * 0.14,
                            y: size.height * 0.20,
                            width: size.width * 0.24,
                            height: size.height * 0.24
                        )
                        context.fill(Path(structureRect), with: .color(.white.opacity(0.05)))
                        context.stroke(Path(structureRect), with: .color(.white.opacity(0.12)), lineWidth: 1)
                    }

                    Text("2026-12-13 18:10:19")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 3))
                        .padding(6)
                }
                .aspectRatio(16.0 / 9.0, contentMode: aspectFill ? .fill : .fit)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
        }
    }
}
