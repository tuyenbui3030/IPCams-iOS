import CoreImage
import IPCamsCore
import IPCamsMedia
import IPCamsNetwork
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Fullscreen single-camera viewer with 8x zoom, PTZ joystick/presets/IR, 1-way & 2-way PTT audio,
/// snapshot sharing, recording, Picture-in-Picture, and live `StreamMetrics` telemetry.
public struct FullscreenCameraView: View {
    public let camera: CameraConfig
    public let container: AppContainer

    @Environment(\.dismiss) private var dismiss

    @State private var pipBridge = PiPBridge()
    @State private var showChrome = true
    @State private var showPTZOverlay = false
    @State private var showAudioBar = false
    @State private var showMetricsOverlay = true
    @State private var showEditor = false
    @State private var statusBanner: String?
    @State private var isCapturingSnapshot = false
    #if canImport(UIKit)
    @State private var shareImage: UIImage?
    @State private var showShareSheet = false
    #endif

    public init(camera: CameraConfig, container: AppContainer) {
        self.camera = camera
        self.container = container
    }

    private var activeCamera: CameraConfig {
        container.cameras.first(where: { $0.id == camera.id }) ?? camera
    }

    private var controller: CameraSessionController {
        container.sessionManager.controller(for: activeCamera)
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            SampleBufferVideoView(
                controller: controller,
                transform: activeCamera.transform,
                isActiveDisplay: true,
                activeDecoderTier: controller.metrics.activeDecoderTier,
                snapshotImage: controller.latestSnapshotCGImage,
                pipBridge: pipBridge,
                onSingleTap: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showChrome.toggle()
                    }
                },
                onDoubleTap: nil,
                onZoomScaleChanged: { scale in
                    container.sessionManager.updateZoomScale(scale, for: activeCamera.id)
                }
            )
            .ignoresSafeArea()

            if showChrome {
                chromeOverlay
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .onAppear {
            container.sessionManager.startSession(for: activeCamera, gridTileCount: 1)
            container.sessionManager.enterFullscreen(cameraID: activeCamera.id)
            showPTZOverlay = activeCamera.ptz.supported
            showAudioBar = activeCamera.audioEnabled || activeCamera.twoWayAudioEnabled
        }
        .onDisappear {
            if controller.isPushToTalkActive {
                controller.stopPushToTalk()
            }
            container.sessionManager.exitFullscreen(cameraID: activeCamera.id)
        }
        #if canImport(UIKit)
        .sheet(isPresented: $showShareSheet) {
            if let shareImage {
                ActivityShareSheet(items: [shareImage])
            }
        }
        #endif
        .sheet(isPresented: $showEditor) {
            CameraEditorView(container: container, camera: activeCamera)
        }
    }

    // MARK: - Chrome Overlay

    private var chromeOverlay: some View {
        VStack(spacing: 12) {
            topBar

            if showMetricsOverlay {
                HStack {
                    StreamMetricsBadge(controller: controller)
                    Spacer()
                }
                .padding(.horizontal, 16)
            }

            if let statusBanner {
                Text(statusBanner)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.75), in: Capsule())
                    .transition(.opacity)
            }

            Spacer()

            if showPTZOverlay {
                PTZOverlayView(
                    camera: activeCamera,
                    container: container,
                    onStatus: { message in
                        showTransientStatus(message)
                    }
                )
                .padding(.horizontal, 16)
            }

            if showAudioBar {
                AudioControlBar(
                    camera: activeCamera,
                    controller: controller,
                    container: container,
                    onStatus: { message in
                        showTransientStatus(message)
                    }
                )
                .padding(.horizontal, 16)
            }

            bottomToolbar
        }
        .padding(.vertical, 12)
        .background(
            VStack {
                LinearGradient(
                    colors: [.black.opacity(0.7), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 110)
                Spacer()
                LinearGradient(
                    colors: [.clear, .black.opacity(0.8)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 140)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        )
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(controller.metrics.isFresh ? Color.green : Color.red)
                        .frame(width: 8, height: 8)
                    Text(activeCamera.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text(connectionSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
            }

            Spacer()

            Button {
                showMetricsOverlay.toggle()
            } label: {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(showMetricsOverlay ? Color.accentColor : .white)
                    .padding(8)
                    .background(.white.opacity(0.12), in: Circle())
            }

            Button {
                showEditor = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(.white.opacity(0.12), in: Circle())
            }
        }
        .padding(.horizontal, 16)
    }

    private var bottomToolbar: some View {
        HStack(spacing: 16) {
            ToolbarToggleButton(
                title: "PTZ",
                icon: "dpad.fill",
                isActive: showPTZOverlay
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showPTZOverlay.toggle()
                }
            }

            ToolbarToggleButton(
                title: "Audio",
                icon: controller.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                isActive: showAudioBar
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showAudioBar.toggle()
                }
            }

            ToolbarToggleButton(
                title: isCapturingSnapshot ? "Saving" : "Snapshot",
                icon: "camera.fill",
                isActive: false
            ) {
                captureSnapshot()
            }

            ToolbarToggleButton(
                title: controller.isRecording ? "Stop" : "Record",
                icon: controller.isRecording ? "stop.circle.fill" : "record.circle",
                isActive: controller.isRecording,
                tint: controller.isRecording ? .red : .accentColor
            ) {
                Task {
                    if controller.isRecording {
                        if let segment = await controller.stopRecording() {
                            showTransientStatus("Saved clip (\(Int(segment.durationSeconds))s)")
                        }
                    } else {
                        do {
                            try await controller.startRecording()
                            showTransientStatus("Recording started")
                        } catch {
                            showTransientStatus("Record failed: \(error.localizedDescription)")
                        }
                    }
                }
            }

            if pipBridge.isPiPSupported {
                ToolbarToggleButton(
                    title: "PiP",
                    icon: pipBridge.isPiPActive ? "pip.exit" : "pip.enter",
                    isActive: pipBridge.isPiPActive
                ) {
                    pipBridge.togglePiP()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 16)
    }

    private var connectionSubtitle: String {
        let routeLabel = controller.resolvedRoute == .remote ? "WAN" : "LAN"
        let profileLabel = controller.activeStreamProfile == .sub ? "Sub" : "Main"
        switch controller.connectionState {
        case .idle: return "Idle"
        case .connecting: return "Connecting..."
        case .live: return "Live • \(routeLabel) • \(profileLabel)"
        case .reconnecting(let attempt): return "Reconnecting (#\(attempt))..."
        case .failed(let msg): return "Error: \(msg)"
        }
    }

    private func captureSnapshot() {
        #if canImport(UIKit)
        guard !isCapturingSnapshot else { return }
        isCapturingSnapshot = true
        Task {
            defer { isCapturingSnapshot = false }
            if let image = await SnapshotCapturer.capture(
                camera: activeCamera,
                controller: controller,
                container: container
            ) {
                shareImage = image
                showShareSheet = true
            } else {
                showTransientStatus("Snapshot unavailable")
            }
        }
        #endif
    }

    private func showTransientStatus(_ message: String) {
        withAnimation {
            statusBanner = message
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if statusBanner == message {
                withAnimation {
                    statusBanner = nil
                }
            }
        }
    }
}

// MARK: - Live Stream Metrics Overlay

private struct StreamMetricsBadge: View {
    let controller: CameraSessionController

    var body: some View {
        let m = controller.metrics
        HStack(spacing: 10) {
            metricChip(label: "FPS", value: String(format: "%.1f / %.1f", m.fpsRendered, m.fpsReceived))
            metricChip(label: "BITRATE", value: String(format: "%.0f kbps", m.bitrateKbps))
            metricChip(label: "TIER", value: tierName(m.activeDecoderTier))
            if m.droppedFrames > 0 {
                metricChip(label: "DROP", value: "\(m.droppedFrames)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.65), in: Capsule())
        .overlay(
            Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    private func metricChip(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
        }
    }

    private func tierName(_ tier: DecoderTier) -> String {
        switch tier {
        case .directSurface: return "Tier 1 (GPU)"
        case .videoToolboxPixelBuffer: return "Tier 2 (VT)"
        case .mjpegSoftware: return "Tier 3 (MJPEG)"
        case .avPlayerHLS: return "Tier 3 (HLS)"
        case .softwareBridge: return "Tier 3 (SW)"
        }
    }
}

// MARK: - PTZ Overlay View (8-Way Joystick + Zoom +/- + Presets 1..8 + Home + IR/LED)

public struct PTZOverlayView: View {
    public let camera: CameraConfig
    public let container: AppContainer
    public let onStatus: (String) -> Void

    @State private var joystickOffset: CGSize = .zero
    @State private var activeDirection: PTZDirection?
    @State private var irModeIndex: Int = 0
    @State private var selectedPresetSlot: Int?

    private let irModes = ["AUTO", "ON", "OFF"]

    public init(
        camera: CameraConfig,
        container: AppContainer,
        onStatus: @escaping (String) -> Void = { _ in }
    ) {
        self.camera = camera
        self.container = container
        self.onStatus = onStatus
    }

    public var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .center, spacing: 18) {
                eightWayJoystick

                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        ptzHoldButton(title: "Zoom +", icon: "plus.magnifyingglass") {
                            await dispatchMove(pan: 0, tilt: 0, zoom: 0.6, commandKey: "zoomIn")
                        } onRelease: {
                            await dispatchStop()
                        }

                        ptzHoldButton(title: "Zoom -", icon: "minus.magnifyingglass") {
                            await dispatchMove(pan: 0, tilt: 0, zoom: -0.6, commandKey: "zoomOut")
                        } onRelease: {
                            await dispatchStop()
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task {
                                await PTZCommandService.goHome(camera: camera, container: container)
                                onStatus("PTZ Home")
                            }
                        } label: {
                            Label("Home", systemImage: "house.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)

                        Button {
                            irModeIndex = (irModeIndex + 1) % irModes.count
                            let mode = irModes[irModeIndex]
                            Task {
                                await PTZCommandService.setIRMode(mode, camera: camera, container: container)
                                onStatus("IR / LED: \(mode)")
                            }
                        } label: {
                            Label("IR: \(irModes[irModeIndex])", systemImage: "lightbulb.led.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Presets 1...8 (tap to recall, long-press to save)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(1...8, id: \.self) { slot in
                        let customName = camera.ptz.presets.first(where: { $0.id == slot })?.name
                        Button {
                            selectedPresetSlot = slot
                            Task {
                                await PTZCommandService.recallPreset(slot, camera: camera, container: container)
                                onStatus("Preset \(slot)")
                            }
                        } label: {
                            VStack(spacing: 2) {
                                Text("P\(slot)")
                                    .font(.caption.weight(.bold))
                                if let customName, !customName.isEmpty {
                                    Text(customName)
                                        .font(.system(size: 9))
                                        .lineLimit(1)
                                }
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                selectedPresetSlot == slot
                                    ? Color.accentColor.opacity(0.55)
                                    : Color.white.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(
                            LongPressGesture(minimumDuration: 0.6).onEnded { _ in
                                Task {
                                    await PTZCommandService.savePreset(slot, camera: camera, container: container)
                                    onStatus("Saved Preset \(slot)")
                                }
                            }
                        )
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private var eightWayJoystick: some View {
        let radius: CGFloat = 46
        return ZStack {
            Circle()
                .fill(Color.white.opacity(0.08))
                .frame(width: radius * 2 + 24, height: radius * 2 + 24)
                .overlay(
                    Circle().stroke(Color.white.opacity(0.16), lineWidth: 1)
                )

            // 8-way cardinal & diagonal guide dots
            ForEach(PTZDirection.allCases, id: \.self) { dir in
                let angle = dir.angleRadians
                Image(systemName: "circle.fill")
                    .font(.system(size: activeDirection == dir ? 7 : 4))
                    .foregroundStyle(activeDirection == dir ? Color.accentColor : Color.white.opacity(0.35))
                    .offset(
                        x: cos(angle) * (radius + 2),
                        y: sin(angle) * (radius + 2)
                    )
            }

            // Draggable thumb
            Circle()
                .fill(activeDirection == nil ? Color.white.opacity(0.28) : Color.accentColor)
                .frame(width: 40, height: 40)
                .shadow(color: .black.opacity(0.4), radius: 4, y: 2)
                .offset(joystickOffset)
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    let distance = hypot(dx, dy)
                    let clampedDistance = min(distance, radius)
                    let angle = atan2(dy, dx)
                    joystickOffset = CGSize(
                        width: cos(angle) * clampedDistance,
                        height: sin(angle) * clampedDistance
                    )

                    guard distance > 10 else { return }
                    let snapped = PTZDirection.from(angleRadians: angle)
                    if snapped != activeDirection {
                        activeDirection = snapped
                        let vector = snapped.velocityVector(
                            invertPan: camera.ptz.invertPan,
                            invertTilt: camera.ptz.invertTilt
                        )
                        Task {
                            await dispatchMove(
                                pan: vector.pan,
                                tilt: vector.tilt,
                                zoom: 0,
                                commandKey: snapped.vendorCommandKey
                            )
                        }
                    }
                }
                .onEnded { _ in
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) {
                        joystickOffset = .zero
                    }
                    if activeDirection != nil {
                        activeDirection = nil
                        Task {
                            await dispatchStop()
                        }
                    }
                }
        )
    }

    private func ptzHoldButton(
        title: String,
        icon: String,
        onPress: @escaping () async -> Void,
        onRelease: @escaping () async -> Void
    ) -> some View {
        Image(systemName: icon)
            .font(.subheadline.weight(.semibold))
            .accessibilityLabel(title)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        Task { await onPress() }
                    }
                    .onEnded { _ in
                        Task { await onRelease() }
                    }
            )
    }

    private func dispatchMove(pan: Double, tilt: Double, zoom: Double, commandKey: String) async {
        await PTZCommandService.continuousMove(
            camera: camera,
            container: container,
            pan: pan,
            tilt: tilt,
            zoom: zoom,
            vendorCommandKey: commandKey
        )
    }

    private func dispatchStop() async {
        await PTZCommandService.stop(camera: camera, container: container)
    }
}

private enum PTZDirection: CaseIterable {
    case east, southEast, south, southWest, west, northWest, north, northEast

    var angleRadians: Double {
        switch self {
        case .east: return 0
        case .southEast: return .pi * 0.25
        case .south: return .pi * 0.5
        case .southWest: return .pi * 0.75
        case .west: return .pi
        case .northWest: return -.pi * 0.75
        case .north: return -.pi * 0.5
        case .northEast: return -.pi * 0.25
        }
    }

    var vendorCommandKey: String {
        switch self {
        case .north: return "up"
        case .south: return "down"
        case .west: return "left"
        case .east: return "right"
        case .northEast: return "up"
        case .northWest: return "up"
        case .southEast: return "down"
        case .southWest: return "down"
        }
    }

    func velocityVector(invertPan: Bool, invertTilt: Bool) -> (pan: Double, tilt: Double) {
        var pan = cos(angleRadians) * 0.6
        var tilt = -sin(angleRadians) * 0.6 // Screen Y down = negative tilt
        if invertPan { pan = -pan }
        if invertTilt { tilt = -tilt }
        return (pan, tilt)
    }

    static func from(angleRadians: Double) -> PTZDirection {
        var normalized = angleRadians
        if normalized < 0 { normalized += 2 * .pi }
        let sector = Int(((normalized + (.pi / 8)) / (.pi / 4)).rounded(.down)) % 8
        switch sector {
        case 0: return .east
        case 1: return .southEast
        case 2: return .south
        case 3: return .southWest
        case 4: return .west
        case 5: return .northWest
        case 6: return .north
        default: return .northEast
        }
    }
}

// MARK: - Audio Control Bar (1-Way Mute/Gain/Squelch Meter + 2-Way PTT)

public struct AudioControlBar: View {
    public let camera: CameraConfig
    public let controller: CameraSessionController
    public let container: AppContainer
    public let onStatus: (String) -> Void

    @State private var gain: Float = 1.0
    @State private var squelchEnabled: Bool = false
    @State private var squelchThresholdDB: Float = -48.0

    public init(
        camera: CameraConfig,
        controller: CameraSessionController,
        container: AppContainer,
        onStatus: @escaping (String) -> Void = { _ in }
    ) {
        self.camera = camera
        self.controller = controller
        self.container = container
        self.onStatus = onStatus
    }

    private var currentDecibels: Float {
        container.sessionManager.latestAudioDecibelsByCamera[camera.id] ?? -96.0
    }

    private var normalizedLevel: Double {
        let clamped = max(-72.0, min(0.0, currentDecibels))
        return Double((clamped + 72.0) / 72.0)
    }

    public var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    controller.setAudioMuted(!controller.isAudioMuted)
                } label: {
                    Image(systemName: controller.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.headline)
                        .foregroundStyle(controller.isAudioMuted ? .white.opacity(0.6) : Color.accentColor)
                        .frame(width: 38, height: 38)
                        .background(Color.white.opacity(0.12), in: Circle())
                }

                // Live audio level meter + squelch marker
                VStack(alignment: .leading, spacing: 4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [.green, .yellow, .red],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(0, geo.size.width * normalizedLevel))

                            if squelchEnabled {
                                let markerRatio = Double((max(-72, min(0, squelchThresholdDB)) + 72) / 72)
                                Rectangle()
                                    .fill(Color.white)
                                    .frame(width: 2, height: 10)
                                    .offset(x: geo.size.width * markerRatio)
                            }
                        }
                    }
                    .frame(height: 6)

                    HStack {
                        Text(String(format: "%.0f dBFS", currentDecibels))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                        Spacer()
                        Text(String(format: "Gain %.1fx", gain))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }

                // 2-Way Push-to-Talk hold button
                if camera.twoWayAudioEnabled {
                    pttHoldButton
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("Gain")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                    Slider(value: $gain, in: 1.0...4.0, step: 0.25)
                        .onChange(of: gain) { _, newValue in
                            controller.setSoftwareAudioGain(newValue)
                        }
                }

                Toggle(isOn: $squelchEnabled) {
                    Text("Squelch")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.85))
                }
                .toggleStyle(.button)
                .controlSize(.mini)
                .onChange(of: squelchEnabled) { _, enabled in
                    controller.setAudioSquelch(enabled: enabled, thresholdDB: squelchThresholdDB)
                }
            }

            if squelchEnabled {
                HStack(spacing: 8) {
                    Text("Threshold")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                    Slider(value: $squelchThresholdDB, in: -72.0 ... -10.0, step: 2.0)
                        .onChange(of: squelchThresholdDB) { _, db in
                            controller.setAudioSquelch(enabled: true, thresholdDB: db)
                        }
                    Text("\(Int(squelchThresholdDB)) dB")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private var pttHoldButton: some View {
        HStack(spacing: 6) {
            Image(systemName: controller.isPushToTalkActive ? "mic.fill" : "mic")
            Text(controller.isPushToTalkActive ? "Talking" : "Hold PTT")
                .font(.caption.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            controller.isPushToTalkActive ? Color.red : Color.accentColor,
            in: Capsule()
        )
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !controller.isPushToTalkActive else { return }
                    do {
                        try controller.startPushToTalk()
                    } catch {
                        onStatus("PTT unavailable: \(error.localizedDescription)")
                    }
                }
                .onEnded { _ in
                    controller.stopPushToTalk()
                }
        )
    }
}

// MARK: - PTZ Command Service (ONVIF + Vendor HTTP)

@MainActor
enum PTZCommandService {
    static func continuousMove(
        camera: CameraConfig,
        container: AppContainer,
        pan: Double,
        tilt: Double,
        zoom: Double,
        vendorCommandKey: String
    ) async {
        if await sendVendorCommandIfAvailable(
            key: vendorCommandKey,
            presetNumber: nil,
            camera: camera,
            container: container
        ) {
            return
        }
        await performONVIF(camera: camera, container: container) { client, profile in
            try await client.continuousMove(profileToken: profile.token, pan: pan, tilt: tilt, zoom: zoom)
        }
    }

    static func stop(camera: CameraConfig, container: AppContainer) async {
        if await sendVendorCommandIfAvailable(
            key: "stop",
            presetNumber: nil,
            camera: camera,
            container: container
        ) {
            return
        }
        await performONVIF(camera: camera, container: container) { client, profile in
            try await client.stop(profileToken: profile.token)
        }
    }

    static func goHome(camera: CameraConfig, container: AppContainer) async {
        if await sendVendorCommandIfAvailable(
            key: "home",
            presetNumber: nil,
            camera: camera,
            container: container
        ) {
            return
        }
        await performONVIF(camera: camera, container: container) { client, profile in
            try await client.gotoHomePosition(profileToken: profile.token)
        }
    }

    static func recallPreset(_ preset: Int, camera: CameraConfig, container: AppContainer) async {
        if await sendVendorCommandIfAvailable(
            key: "presetRecall",
            presetNumber: preset,
            camera: camera,
            container: container
        ) {
            return
        }
        await performONVIF(camera: camera, container: container) { client, profile in
            try await client.gotoPreset(profileToken: profile.token, presetToken: "\(preset)")
        }
    }

    static func savePreset(_ preset: Int, camera: CameraConfig, container: AppContainer) async {
        if await sendVendorCommandIfAvailable(
            key: "presetSet",
            presetNumber: preset,
            camera: camera,
            container: container
        ) {
            return
        }
        await performONVIF(camera: camera, container: container) { client, profile in
            _ = try await client.setPreset(
                profileToken: profile.token,
                presetName: "Preset \(preset)",
                presetToken: "\(preset)"
            )
        }
    }

    static func setIRMode(_ mode: String, camera: CameraConfig, container: AppContainer) async {
        await performONVIF(camera: camera, container: container) { client, profile in
            guard let sourceToken = profile.videoSourceToken else { return }
            try await client.setImagingSettings(
                videoSourceToken: sourceToken,
                settings: ONVIFImagingSettings(irCutFilter: mode)
            )
        }
    }

    private static func sendVendorCommandIfAvailable(
        key: String,
        presetNumber: Int?,
        camera: CameraConfig,
        container: AppContainer
    ) async -> Bool {
        guard let vendorID = camera.vendorId,
              let modelID = camera.modelId,
              let resolved = try? container.vendorCatalog.resolveModel(vendorID: vendorID, modelID: modelID),
              let template = resolved.ptzCommands[key],
              !template.isEmpty,
              !template.hasPrefix("ONVIF:") else {
            return false
        }

        let password = await container.password(for: camera)
        let endpoint = await container.networkResolver.resolveEndpoint(for: camera).endpoint
        let httpPort = container.vendorExtrasByCompositeKey["\(vendorID):\(modelID)"]?.defaultPorts["http"] ?? 80
        let values = VendorPlaceholderValues(
            username: camera.username,
            password: password,
            presetNumber: presetNumber,
            channel: Int(container.vendorExtrasByCompositeKey["\(vendorID):\(modelID)"]?.defaultChannel ?? "1") ?? 1,
            host: endpoint.host,
            port: httpPort,
            urlEncodeCredentials: true
        )
        let expandedPath = container.vendorCatalog.expand(template, values: values)
        let urlString: String
        if expandedPath.lowercased().contains("://") {
            urlString = expandedPath
        } else {
            let httpEndpoint = NetworkEndpoint(
                host: endpoint.host,
                port: endpoint.useTLS ? 443 : httpPort,
                path: expandedPath,
                useTLS: endpoint.useTLS
            )
            urlString = httpEndpoint.formattedAddress()
        }

        guard let url = URL(string: urlString) else { return false }
        let session = TLSPolicySessionDelegate.makeSession(policy: camera.tlsPolicy)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        _ = try? await session.data(for: request)
        return true
    }

    private static func performONVIF(
        camera: CameraConfig,
        container: AppContainer,
        operation: (ONVIFClient, ONVIFProfile) async throws -> Void
    ) async {
        let endpoint = await container.networkResolver.resolveEndpoint(for: camera).endpoint
        let compositeKey = "\(camera.vendorId ?? ""):\(camera.modelId ?? "")"
        let onvifPort = container.vendorExtrasByCompositeKey[compositeKey]?.defaultPorts["onvif"] ?? 80
        let scheme = endpoint.useTLS ? "https" : "http"
        guard let deviceURL = URL(string: "\(scheme)://\(endpoint.host):\(onvifPort)/onvif/device_service") else {
            return
        }
        let password = await container.password(for: camera)
        let client = ONVIFClient(
            deviceServiceURL: deviceURL,
            username: camera.username,
            password: password,
            tlsPolicy: camera.tlsPolicy,
            authMethod: camera.authMethod
        )
        guard let profiles = try? await client.getProfiles(),
              let primary = profiles.first(where: { $0.ptzNodeToken != nil }) ?? profiles.first else {
            return
        }
        try? await operation(client, primary)
    }
}

// MARK: - Snapshot Capturer & Share Sheet

#if canImport(UIKit)

enum SnapshotCapturer {
    @MainActor
    static func capture(
        camera: CameraConfig,
        controller: CameraSessionController,
        container: AppContainer
    ) async -> UIImage? {
        if let cgImage = controller.latestSnapshotCGImage {
            return UIImage(cgImage: cgImage)
        }

        if controller.metrics.activeDecoderTier == .avPlayerHLS || controller.config.protocolMode == .httpVideo {
            controller.hlsAdapter.ensureVideoOutputAttached()
            var hlsFrame = controller.hlsAdapter.copyCurrentFrame(cameraID: camera.id, extractLuma: false)
            if hlsFrame == nil {
                try? await Task.sleep(nanoseconds: 60_000_000)
                hlsFrame = controller.hlsAdapter.copyCurrentFrame(cameraID: camera.id, extractLuma: false)
            }
            if let pixelBuffer = hlsFrame?.pixelBuffer {
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                let context = CIContext()
                if let cgImage = context.createCGImage(ciImage, from: ciImage.extent) {
                    return UIImage(cgImage: cgImage)
                }
            }
        } else if let frame = controller.hlsAdapter.copyCurrentFrame(cameraID: camera.id, extractLuma: false),
                  let pixelBuffer = frame.pixelBuffer {
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let context = CIContext()
            if let cgImage = context.createCGImage(ciImage, from: ciImage.extent) {
                return UIImage(cgImage: cgImage)
            }
        }

        guard let snapshotPath = camera.snapshotPath, !snapshotPath.isEmpty else {
            return nil
        }

        let endpoint = await container.networkResolver.resolveEndpoint(for: camera).endpoint
        let url: URL?
        if snapshotPath.lowercased().contains("://") {
            url = URL(string: snapshotPath)
        } else {
            let httpEndpoint = NetworkEndpoint(
                host: endpoint.host,
                port: endpoint.useTLS ? 443 : 80,
                path: snapshotPath,
                useTLS: endpoint.useTLS
            )
            url = URL(string: httpEndpoint.formattedAddress())
        }
        guard let targetURL = url else { return nil }

        let session = TLSPolicySessionDelegate.makeSession(policy: camera.tlsPolicy)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: targetURL)
        let password = await container.password(for: camera)

        if let (data, response) = try? await session.data(for: request),
           let http = response as? HTTPURLResponse {
            if http.statusCode == 401, let user = camera.username {
                let authHeaders = http.allHeaderFields.compactMap { k, v -> String? in
                    guard (k as? String)?.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame else { return nil }
                    return v as? String
                }
                HTTPDigestAuth.applyAuthorization(
                    to: &request,
                    authMethod: camera.authMethod,
                    wwwAuthenticateHeaders: authHeaders,
                    username: user,
                    password: password ?? ""
                )
                if let (retryData, _) = try? await session.data(for: request),
                   let image = UIImage(data: retryData) {
                    return image
                }
            } else if let image = UIImage(data: data) {
                return image
            }
        }
        return nil
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#endif

private struct ToolbarToggleButton: View {
    let title: String
    let icon: String
    let isActive: Bool
    var tint: Color = .accentColor
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(isActive ? tint : Color.white)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }
}
