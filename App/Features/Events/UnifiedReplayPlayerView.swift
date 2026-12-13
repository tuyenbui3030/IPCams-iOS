import AVFoundation
import AVKit
import IPCamsCore
import IPCamsMedia
import IPCamsNetwork
import SwiftUI
import UIKit

public struct UnifiedReplayPlayerView: View {
    public enum ReplaySpeed: Double, CaseIterable, Identifiable {
        case half = 0.5
        case normal = 1.0
        case double = 2.0
        case timelapse = 4.0

        public var id: Double { rawValue }

        public var label: String {
            switch self {
            case .half: return "0.5x"
            case .normal: return "1x"
            case .double: return "2x"
            case .timelapse: return "4x"
            }
        }
    }

    private let event: CameraEvent
    private let container: AppContainer

    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer = AVPlayer()
    @State private var playbackConfig: ReplayPlaybackConfiguration?
    @State private var selectedSpeed: ReplaySpeed = .normal
    @State private var isLoading: Bool = true
    @State private var loadError: String?
    @State private var showROIOverlay: Bool = true
    @State private var isPinned: Bool
    @State private var statusObservation: NSKeyValueObservation?
    @State private var reloadTrigger: UUID = UUID()

    public init(event: CameraEvent, container: AppContainer) {
        self.event = event
        self.container = container
        _isPinned = State(initialValue: event.isPinned)
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                playerViewport
                speedSelectorBar
                metadataFooterCard
            }
            .padding()
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(event.cameraName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Close") {
                    dismiss()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    togglePin()
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(isPinned ? Color.orange : Color.primary)
                }
            }
        }
        .task(id: reloadTrigger) {
            await loadReplaySource()
        }
        .onDisappear {
            statusObservation?.invalidate()
            statusObservation = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    private var playerViewport: some View {
        ZStack {
            VideoPlayer(player: player)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            if showROIOverlay, let roi = event.roiNormalized?.clamped, roi.area > 0 {
                GeometryReader { geo in
                    let rect = CGRect(
                        x: roi.x * geo.size.width,
                        y: roi.y * geo.size.height,
                        width: roi.width * geo.size.width,
                        height: roi.height * geo.size.height
                    )
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(EventsPresentation.color(for: event.kind), lineWidth: 2)
                            .background(
                                EventsPresentation.color(for: event.kind).opacity(0.12)
                            )
                            .frame(width: max(12, rect.width), height: max(12, rect.height))
                            .position(x: rect.midX, y: rect.midY)
                    }
                }
                .allowsHitTesting(false)
            }

            // Top overlay badges (Source + ROI toggle badge)
            VStack {
                HStack {
                    Label(
                        EventsPresentation.label(for: event.source),
                        systemImage: EventsPresentation.iconName(for: event.source)
                    )
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    if event.roiNormalized != nil {
                        Button {
                            showROIOverlay.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: showROIOverlay ? "viewfinder.circle.fill" : "viewfinder.circle")
                                Text("ROI • \(EventsPresentation.label(for: event.kind))")
                                if let conf = event.confidence {
                                    Text("\(Int((conf * 100.0).rounded()))%")
                                }
                            }
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                showROIOverlay
                                    ? EventsPresentation.color(for: event.kind).opacity(0.85)
                                    : Color.black.opacity(0.55),
                                in: Capsule()
                            )
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                Spacer()
            }

            if isLoading {
                ZStack {
                    Color.black.opacity(0.45)
                    ProgressView("Preparing replay…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let loadError {
                ZStack {
                    Color.black.opacity(0.75)
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(.yellow)
                        Text(loadError)
                            .font(.caption)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .padding(.horizontal)
                        if let resolvedURL = playbackConfig?.url {
                            Text(resolvedURL.absoluteString)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(2)
                                .padding(.horizontal)
                        }
                        Button("Retry") {
                            reloadTrigger = UUID()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding()
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
    }

    private var speedSelectorBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Playback Speed", systemImage: "speedometer")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if selectedSpeed == .timelapse {
                    Text("Time-lapse")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 8) {
                ForEach(ReplaySpeed.allCases) { speed in
                    let isSelected = selectedSpeed == speed
                    Button {
                        applySpeed(speed)
                    } label: {
                        Text(speed == .timelapse ? "4x Time-lapse" : speed.label)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.15))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var metadataFooterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Event Metadata")
                .font(.subheadline.weight(.semibold))

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    metadataLabel("Camera")
                    Text(event.cameraName)
                        .font(.subheadline)
                }
                GridRow {
                    metadataLabel("Timestamp")
                    Text(event.timestamp.formatted(date: .abbreviated, time: .standard))
                        .font(.subheadline.monospacedDigit())
                }
                GridRow {
                    metadataLabel("Event Type")
                    Label(
                        EventsPresentation.label(for: event.kind),
                        systemImage: EventsPresentation.iconName(for: event.kind)
                    )
                    .font(.subheadline)
                    .foregroundStyle(EventsPresentation.color(for: event.kind))
                }
                GridRow {
                    metadataLabel("Confidence")
                    if let confidence = event.confidence {
                        Text("\(Int((confidence * 100.0).rounded()))%")
                            .font(.subheadline.monospacedDigit())
                    } else {
                        Text("N/A")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    metadataLabel("Source")
                    Text(EventsPresentation.label(for: event.source))
                        .font(.subheadline)
                }
                if let duration = playbackConfig?.durationSeconds ?? (event.durationSeconds > 0 ? event.durationSeconds : nil) {
                    GridRow {
                        metadataLabel("Duration")
                        Text(EventsPresentation.formattedDuration(duration))
                            .font(.subheadline.monospacedDigit())
                    }
                }
                if let roi = event.roiNormalized {
                    GridRow {
                        metadataLabel("ROI Box")
                        Text(String(format: "x:%.2f y:%.2f w:%.2f h:%.2f", roi.x, roi.y, roi.width, roi.height))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func metadataLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func applySpeed(_ speed: ReplaySpeed) {
        selectedSpeed = speed
        let rate = Float(speed.rawValue)
        player.defaultRate = rate
        if player.timeControlStatus == .playing || player.rate > 0 {
            player.rate = rate
        }
    }

    private func togglePin() {
        let target = !isPinned
        Task {
            do {
                try await container.pinEvent(id: event.id, pinned: target)
                isPinned = target
            } catch {
                loadError = "Failed to update pin status: \(error.localizedDescription)"
            }
        }
    }

    private func loadReplaySource() async {
        isLoading = true
        loadError = nil
        statusObservation?.invalidate()
        statusObservation = nil

        do {
            let adapter = try await makeReplayAdapter()
            let config = try await adapter.resolvePlaybackConfiguration()
            let item = try await adapter.makePlayerItem()

            playbackConfig = config

            if config.isRTSPStream {
                // AVPlayer does not natively decode raw RTSP streams without an HLS/MP4 bridge;
                // still attach item and report clear error if AVPlayerItem enters .failed.
                observeItemStatus(item)
                player.replaceCurrentItem(with: item)
                player.defaultRate = Float(selectedSpeed.rawValue)
                player.playImmediately(atRate: Float(selectedSpeed.rawValue))
                isLoading = false
                return
            }

            observeItemStatus(item)
            player.replaceCurrentItem(with: item)
            player.defaultRate = Float(selectedSpeed.rawValue)
            player.playImmediately(atRate: Float(selectedSpeed.rawValue))
            isLoading = false
        } catch {
            isLoading = false
            loadError = error.localizedDescription
        }
    }

    private func observeItemStatus(_ item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { observed, _ in
            let status = observed.status
            let errorDescription = observed.error?.localizedDescription
            Task { @MainActor in
                switch status {
                case .failed:
                    loadError = errorDescription ?? "Unable to decode replay stream."
                case .readyToPlay:
                    loadError = nil
                    if player.timeControlStatus != .paused {
                        player.rate = Float(selectedSpeed.rawValue)
                    }
                default:
                    break
                }
            }
        }
    }

    private func makeReplayAdapter() async throws -> any ReplaySourceAdapter {
        let endDate = event.durationSeconds > 0
            ? event.timestamp.addingTimeInterval(event.durationSeconds)
            : nil

        switch event.source {
        case .local:
            if let fileURL = EventsPresentation.resolveLocalVideoURL(for: event) {
                return LocalMP4ReplayAdapter(
                    fileURL: fileURL,
                    title: event.cameraName,
                    startDate: event.timestamp,
                    endDate: endDate
                )
            }
            if let remote = event.remoteURI, let url = URL(string: remote), url.scheme != nil {
                return HLSReplayAdapter(
                    streamURL: url,
                    durationSeconds: event.durationSeconds > 0 ? event.durationSeconds : nil,
                    startDate: event.timestamp,
                    endDate: endDate,
                    title: event.cameraName
                )
            }
            throw ReplayAdapterResolutionError.missingLocalClip

        case .onvifProfileG:
            guard let camera = container.cameras.first(where: { $0.id == event.cameraID }) else {
                if let fileURL = EventsPresentation.resolveLocalVideoURL(for: event) {
                    return LocalMP4ReplayAdapter(
                        fileURL: fileURL,
                        title: event.cameraName,
                        startDate: event.timestamp,
                        endDate: endDate
                    )
                }
                throw ReplayAdapterResolutionError.missingCameraForONVIF
            }
            let password = await container.password(for: camera)
            let baseEndpoint = camera.homeEndpoint
            let deviceURLString: String
            if baseEndpoint.path.isEmpty || baseEndpoint.path == "/" {
                let portEndpoint = NetworkEndpoint(
                    host: baseEndpoint.host,
                    port: baseEndpoint.port == 554 ? 80 : baseEndpoint.port,
                    path: "/onvif/device_service",
                    useTLS: baseEndpoint.useTLS
                )
                deviceURLString = portEndpoint.formattedAddress()
            } else {
                deviceURLString = baseEndpoint.formattedAddress()
            }
            guard let deviceURL = URL(string: deviceURLString) else {
                throw ReplayAdapterResolutionError.invalidONVIFServiceURL
            }
            let client = ONVIFClient(
                deviceServiceURL: deviceURL,
                username: camera.username,
                password: password,
                tlsPolicy: camera.tlsPolicy,
                authMethod: camera.authMethod
            )
            let token = event.remoteURI ?? event.id.uuidString
            return ONVIFProfileGReplayAdapter(
                onvifClient: client,
                recordingToken: token,
                transport: .rtspOverTCP,
                startDate: event.timestamp,
                endDate: endDate,
                username: camera.username,
                password: password,
                title: event.cameraName
            )

        case .sdCard, .cloud:
            if let remote = event.remoteURI, let url = URL(string: remote), url.scheme != nil {
                return HLSReplayAdapter(
                    streamURL: url,
                    durationSeconds: event.durationSeconds > 0 ? event.durationSeconds : nil,
                    startDate: event.timestamp,
                    endDate: endDate,
                    title: event.cameraName
                )
            }
            if let fileURL = EventsPresentation.resolveLocalVideoURL(for: event) {
                return LocalMP4ReplayAdapter(
                    fileURL: fileURL,
                    title: event.cameraName,
                    startDate: event.timestamp,
                    endDate: endDate
                )
            }
            throw ReplayAdapterResolutionError.missingRemoteStreamURI
        }
    }
}

private enum ReplayAdapterResolutionError: LocalizedError {
    case missingLocalClip
    case missingCameraForONVIF
    case invalidONVIFServiceURL
    case missingRemoteStreamURI

    var errorDescription: String? {
        switch self {
        case .missingLocalClip:
            return "The local recording file is no longer available on disk."
        case .missingCameraForONVIF:
            return "Camera configuration for ONVIF Profile G replay could not be found."
        case .invalidONVIFServiceURL:
            return "Invalid ONVIF device service URL for this camera."
        case .missingRemoteStreamURI:
            return "No stream URI is attached to this SD card or cloud event."
        }
    }
}
