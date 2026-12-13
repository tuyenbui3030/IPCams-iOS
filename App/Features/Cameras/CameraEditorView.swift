import IPCamsAnalytics
import IPCamsCore
import SwiftUI

/// Full configuration editor for creating or editing a `CameraConfig`, including Keychain credentials,
/// Home/Remote endpoints, 10 protocol modes, 16x9 interactive motion grid, AI checkboxes, and recording.
public struct CameraEditorView: View {
    public let container: AppContainer
    public let existingCamera: CameraConfig?

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var isEnabled: Bool
    @State private var vendorId: String?
    @State private var modelId: String?
    @State private var protocolMode: CameraProtocol
    @State private var streamProfile: StreamProfile
    @State private var authMethod: AuthMethod
    @State private var tlsPolicy: TLSPolicy

    @State private var homeHost: String
    @State private var homePort: Int
    @State private var homePath: String
    @State private var homeUseTLS: Bool

    @State private var hasRemoteEndpoint: Bool
    @State private var remoteHost: String
    @State private var remotePort: Int
    @State private var remotePath: String
    @State private var remoteUseTLS: Bool

    @State private var homeWiFiSSIDs: [String]
    @State private var newSSIDInput: String = ""

    @State private var mainStreamPath: String
    @State private var subStreamPath: String
    @State private var snapshotPath: String

    @State private var username: String
    @State private var passwordInput: String = ""
    @State private var passwordLoaded: Bool = false

    @State private var tags: [String]
    @State private var newTagInput: String = ""

    @State private var transform: VideoTransform
    @State private var ptz: PTZSettings
    @State private var audioEnabled: Bool
    @State private var twoWayAudioEnabled: Bool
    @State private var motion: MotionSettings
    @State private var ai: AISettings
    @State private var recording: RecordingSettings

    @State private var isSaving = false
    @State private var errorMessage: String?

    public init(container: AppContainer, camera: CameraConfig? = nil) {
        self.container = container
        self.existingCamera = camera

        let cam = camera ?? CameraConfig(
            name: "New Camera",
            protocolMode: .rtspTCP,
            streamProfile: .auto,
            authMethod: .digest,
            tlsPolicy: .modernStrict,
            homeEndpoint: NetworkEndpoint(host: "", port: 554),
            mainStreamPath: "/stream1"
        )

        _name = State(initialValue: cam.name)
        _isEnabled = State(initialValue: cam.isEnabled)
        _vendorId = State(initialValue: cam.vendorId)
        _modelId = State(initialValue: cam.modelId)
        _protocolMode = State(initialValue: cam.protocolMode)
        _streamProfile = State(initialValue: cam.streamProfile)
        _authMethod = State(initialValue: cam.authMethod)
        _tlsPolicy = State(initialValue: cam.tlsPolicy)

        _homeHost = State(initialValue: cam.homeEndpoint.host)
        _homePort = State(initialValue: cam.homeEndpoint.port)
        _homePath = State(initialValue: cam.homeEndpoint.path)
        _homeUseTLS = State(initialValue: cam.homeEndpoint.useTLS)

        _hasRemoteEndpoint = State(initialValue: cam.remoteEndpoint != nil)
        _remoteHost = State(initialValue: cam.remoteEndpoint?.host ?? "")
        _remotePort = State(initialValue: cam.remoteEndpoint?.port ?? cam.homeEndpoint.port)
        _remotePath = State(initialValue: cam.remoteEndpoint?.path ?? cam.homeEndpoint.path)
        _remoteUseTLS = State(initialValue: cam.remoteEndpoint?.useTLS ?? cam.homeEndpoint.useTLS)

        _homeWiFiSSIDs = State(initialValue: cam.homeWiFiSSIDs)
        _mainStreamPath = State(initialValue: cam.mainStreamPath)
        _subStreamPath = State(initialValue: cam.subStreamPath ?? "")
        _snapshotPath = State(initialValue: cam.snapshotPath ?? "")
        _username = State(initialValue: cam.username ?? "")
        _tags = State(initialValue: cam.tags)

        _transform = State(initialValue: cam.transform)
        _ptz = State(initialValue: cam.ptz)
        _audioEnabled = State(initialValue: cam.audioEnabled)
        _twoWayAudioEnabled = State(initialValue: cam.twoWayAudioEnabled)
        _motion = State(initialValue: cam.motion)
        _ai = State(initialValue: cam.ai)
        _recording = State(initialValue: cam.recording)
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }

                generalSection
                protocolAndStreamsSection
                homeNetworkSection
                remoteNetworkSection
                credentialsAndTLSSection
                videoTransformSection
                ptzSection
                audioSection
                motionSection
                aiSection
                recordingSection
                tagsSection
            }
            .navigationTitle(existingCamera == nil ? "New Camera" : "Edit Camera")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || homeHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .task {
                if let existingCamera, !passwordLoaded {
                    passwordLoaded = true
                    if let existingPassword = await container.password(for: existingCamera) {
                        passwordInput = existingPassword
                    }
                }
            }
        }
    }

    // MARK: - Form Sections

    private var generalSection: some View {
        Section("General") {
            TextField("Camera Name", text: $name)
            Toggle("Enabled", isOn: $isEnabled)
            if let vendorId, let modelId {
                LabeledContent("Template", value: "\(vendorId):\(modelId)")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var protocolAndStreamsSection: some View {
        Section("Protocol & Stream Paths") {
            Picker("Protocol", selection: $protocolMode) {
                ForEach(CameraProtocol.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            Picker("Stream Profile", selection: $streamProfile) {
                ForEach(StreamProfile.allCases, id: \.self) { profile in
                    Text(profile.displayName).tag(profile)
                }
            }

            TextField("Main Stream Path (e.g. /stream1)", text: $mainStreamPath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("Sub Stream Path (optional)", text: $subStreamPath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            TextField("Snapshot Path (optional)", text: $snapshotPath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    private var homeNetworkSection: some View {
        Section("Home / LAN Endpoint") {
            TextField("Host or IP Address", text: $homeHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            HStack {
                Text("Port")
                Spacer()
                TextField("554", value: $homePort, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
            }

            TextField("Base Path (optional)", text: $homePath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            Toggle("Use TLS (HTTPS / RTSPS)", isOn: $homeUseTLS)
        }
    }

    private var remoteNetworkSection: some View {
        Section("Remote / WAN Endpoint & Home Wi-Fi") {
            Toggle("Configure Remote Endpoint", isOn: $hasRemoteEndpoint)

            if hasRemoteEndpoint {
                TextField("Remote Host or DDNS", text: $remoteHost)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                HStack {
                    Text("Remote Port")
                    Spacer()
                    TextField("554", value: $remotePort, format: .number)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                }

                TextField("Remote Path (optional)", text: $remotePath)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Toggle("Remote Uses TLS", isOn: $remoteUseTLS)
            }

            ForEach(homeWiFiSSIDs, id: \.self) { ssid in
                HStack {
                    Label(ssid, systemImage: "wifi")
                    Spacer()
                    Button(role: .destructive) {
                        homeWiFiSSIDs.removeAll { $0 == ssid }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                TextField("Home Wi-Fi SSID", text: $newSSIDInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") {
                    let trimmed = newSSIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !homeWiFiSSIDs.contains(trimmed) {
                        homeWiFiSSIDs.append(trimmed)
                    }
                    newSSIDInput = ""
                }
                .disabled(newSSIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Button {
                Task {
                    let state = await container.networkResolver.snapshotState()
                    if let ssid = state.currentSSID, !ssid.isEmpty, !homeWiFiSSIDs.contains(ssid) {
                        homeWiFiSSIDs.append(ssid)
                    }
                }
            } label: {
                Label("Add Current Wi-Fi SSID", systemImage: "wifi.circle")
            }
        }
    }

    private var credentialsAndTLSSection: some View {
        Section("Authentication & TLS") {
            Picker("Auth Method", selection: $authMethod) {
                ForEach(AuthMethod.allCases, id: \.self) { method in
                    Text(method.rawValue.capitalized).tag(method)
                }
            }

            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("Password (stored in Keychain)", text: $passwordInput)

            Picker("TLS Policy", selection: $tlsPolicy) {
                Text("Modern Strict").tag(TLSPolicy.modernStrict)
                Text("Allow Self-Signed (TOFU)").tag(TLSPolicy.allowSelfSigned)
                Text("Legacy (TLS 1.0+)").tag(TLSPolicy.legacy)
            }
        }
    }

    private var videoTransformSection: some View {
        Section("Video Transform") {
            Picker("Rotation", selection: $transform.rotationDegrees) {
                Text("0°").tag(0)
                Text("90°").tag(90)
                Text("180°").tag(180)
                Text("270°").tag(270)
            }
            .pickerStyle(.segmented)

            Toggle("Flip Horizontal", isOn: $transform.flipHorizontal)
            Toggle("Flip Vertical", isOn: $transform.flipVertical)
            Toggle("Aspect Fill (Crop to Tile)", isOn: $transform.aspectFill)
        }
    }

    private var ptzSection: some View {
        Section("PTZ Controls") {
            Toggle("PTZ Supported", isOn: $ptz.supported)
            if ptz.supported {
                Toggle("Invert Pan Axis", isOn: $ptz.invertPan)
                Toggle("Invert Tilt Axis", isOn: $ptz.invertTilt)

                NavigationLink("Presets (\(ptz.presets.count) named)") {
                    PTZPresetsEditorView(presets: $ptz.presets)
                }
            }
        }
    }

    private var audioSection: some View {
        Section("Audio") {
            Toggle("1-Way Audio Enabled", isOn: $audioEnabled)
            Toggle("2-Way Push-to-Talk Enabled", isOn: $twoWayAudioEnabled)
        }
    }

    private var motionSection: some View {
        Section("Motion Detection (16×9 Grid)") {
            Toggle("In-App Motion Detection", isOn: $motion.enabled)
            if motion.enabled {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Sensitivity")
                        Spacer()
                        Text("\(Int((motion.sensitivity * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $motion.sensitivity, in: 0.05...1.0, step: 0.05)
                }

                Toggle("On-Camera Motion Metadata", isOn: $motion.onCameraMotion)
                Toggle("Auto Digital Zoom & Track", isOn: $motion.autoZoomTrack)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Active Zones (\(motion.activeCellCount)/144)")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Button("All") {
                            motion.gridMaskHex = MotionSettings.allEnabledGridMaskHex
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button("Clear") {
                            motion.gridMaskHex = MotionSettings.allDisabledGridMaskHex
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    MotionGridEditorView(gridMaskHex: $motion.gridMaskHex)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var aiSection: some View {
        Section("On-Device AI Detection") {
            Toggle("Enable On-Device AI", isOn: $ai.enabled)
            if ai.enabled {
                Toggle("Run Only on Motion", isOn: $ai.runOnlyOnMotion)
                Toggle("Detect Person", isOn: $ai.detectPerson)
                Toggle("Detect Pet", isOn: $ai.detectPet)
                Toggle("Detect Vehicle", isOn: $ai.detectVehicle)
                Toggle("Detect Face", isOn: $ai.detectFace)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Confidence Threshold")
                        Spacer()
                        Text("\(Int((ai.confidenceThreshold * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $ai.confidenceThreshold, in: 0.2...0.95, step: 0.05)
                }
            }
        }
    }

    private var recordingSection: some View {
        Section("Recording & Upload Destinations") {
            Toggle("Recording Enabled", isOn: $recording.enabled)
            Toggle("Zero-CPU Passthrough Only", isOn: $recording.passthroughOnly)
            Toggle("Burn Timestamp Overlay", isOn: $recording.burnTimestamp)

            Stepper("Pre-Record Buffer: \(recording.preRecordSeconds)s", value: $recording.preRecordSeconds, in: 0...30)
            Stepper("Post-Record Buffer: \(recording.postRecordSeconds)s", value: $recording.postRecordSeconds, in: 0...60)
            Stepper("Max Segment: \(recording.maxSegmentMinutes) min", value: $recording.maxSegmentMinutes, in: 1...60)
            Stepper("Max Size: \(recording.maxSegmentMB) MB", value: $recording.maxSegmentMB, in: 32...2048, step: 32)

            VStack(alignment: .leading, spacing: 8) {
                Text("Upload Destinations")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                destinationToggle("Local Storage", mask: .local)
                destinationToggle("Cloud / iCloud Drive", mask: .cloud)
                destinationToggle("FTP / FTPS", mask: .ftp)
                destinationToggle("Telegram Bot", mask: .telegram)
                destinationToggle("HTTP(S) Webhook", mask: .webhook)
            }
        }
    }

    private func destinationToggle(_ title: String, mask: UploadDestinationMask) -> some View {
        Toggle(
            title,
            isOn: Binding(
                get: { recording.destinations.contains(mask) },
                set: { enabled in
                    if enabled {
                        recording.destinations.insert(mask)
                    } else {
                        recording.destinations.remove(mask)
                    }
                }
            )
        )
    }

    private var tagsSection: some View {
        Section("Tags") {
            if !tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tags, id: \.self) { tag in
                            HStack(spacing: 4) {
                                Text("#\(tag)")
                                    .font(.caption.weight(.medium))
                                Button {
                                    tags.removeAll { $0 == tag }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                        }
                    }
                }
            }

            HStack {
                TextField("Add tag (e.g. Front Yard)", text: $newTagInput)
                Button("Add") {
                    let trimmed = newTagInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !tags.contains(trimmed) {
                        tags.append(trimmed)
                    }
                    newTagInput = ""
                }
                .disabled(newTagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    // MARK: - Save

    private func save() async {
        isSaving = true
        defer { isSaving = false }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHomeHost = homeHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRemoteHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)

        let remoteEndpoint: NetworkEndpoint? = (hasRemoteEndpoint && !trimmedRemoteHost.isEmpty)
            ? NetworkEndpoint(
                host: trimmedRemoteHost,
                port: max(1, min(65535, remotePort)),
                path: remotePath,
                useTLS: remoteUseTLS
            )
            : nil

        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSub = subStreamPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSnap = snapshotPath.trimmingCharacters(in: .whitespacesAndNewlines)

        let config = CameraConfig(
            id: existingCamera?.id ?? UUID(),
            name: trimmedName,
            vendorId: vendorId,
            modelId: modelId,
            protocolMode: protocolMode,
            streamProfile: streamProfile,
            authMethod: authMethod,
            tlsPolicy: tlsPolicy,
            homeEndpoint: NetworkEndpoint(
                host: trimmedHomeHost,
                port: max(1, min(65535, homePort)),
                path: homePath,
                useTLS: homeUseTLS
            ),
            remoteEndpoint: remoteEndpoint,
            homeWiFiSSIDs: homeWiFiSSIDs,
            mainStreamPath: mainStreamPath.trimmingCharacters(in: .whitespacesAndNewlines),
            subStreamPath: trimmedSub.isEmpty ? nil : trimmedSub,
            snapshotPath: trimmedSnap.isEmpty ? nil : trimmedSnap,
            username: trimmedUser.isEmpty ? nil : trimmedUser,
            credentialKeychainID: existingCamera?.credentialKeychainID,
            tags: tags,
            ptz: ptz,
            motion: motion,
            ai: ai,
            recording: recording,
            transform: transform,
            audioEnabled: audioEnabled,
            twoWayAudioEnabled: twoWayAudioEnabled,
            batteryPercent: existingCamera?.batteryPercent,
            isEnabled: isEnabled,
            createdAt: existingCamera?.createdAt ?? Date(),
            updatedAt: Date()
        )

        let passwordToSave: String?
        if existingCamera == nil {
            passwordToSave = passwordInput.isEmpty ? nil : passwordInput
        } else {
            passwordToSave = passwordLoaded ? passwordInput : nil
        }

        do {
            try await container.saveCamera(config, password: passwordToSave)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Interactive 16x9 Motion Grid Editor

public struct MotionGridEditorView: View {
    @Binding public var gridMaskHex: String

    @State private var dragPaintValue: Bool?

    private let columns = MotionSettings.gridColumns
    private let rows = MotionSettings.gridRows

    public init(gridMaskHex: Binding<String>) {
        self._gridMaskHex = gridMaskHex
    }

    public var body: some View {
        let matrix = MotionSettings.decodeGridMask(gridMaskHex)

        GeometryReader { geo in
            let cellW = geo.size.width / CGFloat(columns)
            let cellH = geo.size.height / CGFloat(rows)

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.6))

                VStack(spacing: 1) {
                    ForEach(0..<rows, id: \.self) { row in
                        HStack(spacing: 1) {
                            ForEach(0..<columns, id: \.self) { col in
                                let active = matrix[row][col]
                                Rectangle()
                                    .fill(active ? Color.accentColor.opacity(0.65) : Color.white.opacity(0.08))
                            }
                        }
                    }
                }
                .padding(2)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let col = min(max(0, Int(value.location.x / max(1, cellW))), columns - 1)
                        let row = min(max(0, Int(value.location.y / max(1, cellH))), rows - 1)
                        var updated = MotionSettings.decodeGridMask(gridMaskHex)
                        if dragPaintValue == nil {
                            dragPaintValue = !updated[row][col]
                        }
                        if let paint = dragPaintValue, updated[row][col] != paint {
                            updated[row][col] = paint
                            gridMaskHex = MotionSettings.encodeGridMask(updated)
                        }
                    }
                    .onEnded { _ in
                        dragPaintValue = nil
                    }
            )
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
    }
}

// MARK: - PTZ Presets 1..8 Editor

private struct PTZPresetsEditorView: View {
    @Binding var presets: [PTZPreset]

    var body: some View {
        Form {
            ForEach(1...8, id: \.self) { slot in
                HStack {
                    Text("Preset \(slot)")
                        .frame(width: 80, alignment: .leading)
                    TextField(
                        "Label (optional)",
                        text: Binding(
                            get: { presets.first(where: { $0.id == slot })?.name ?? "" },
                            set: { newValue in
                                let trimmed = newValue
                                if let idx = presets.firstIndex(where: { $0.id == slot }) {
                                    if trimmed.isEmpty {
                                        presets.remove(at: idx)
                                    } else {
                                        presets[idx].name = trimmed
                                    }
                                } else if !trimmed.isEmpty {
                                    presets.append(PTZPreset(id: slot, name: trimmed))
                                    presets.sort { $0.id < $1.id }
                                }
                            }
                        )
                    )
                }
            }
        }
        .navigationTitle("PTZ Presets")
    }
}

// MARK: - CameraProtocol Display Helpers

extension CameraProtocol {
    var displayName: String {
        switch self {
        case .snapshotJPEG: return "Snapshot (JPEG)"
        case .mjpegPush: return "Server Push (MJPEG)"
        case .httpVideo: return "HTTP Video / HLS"
        case .rtspTCP: return "RTSP over TCP"
        case .rtspUDP: return "RTSP over UDP"
        case .rtspMulticast: return "RTSP Multicast"
        case .proprietary: return "Proprietary"
        case .p2p: return "P2P"
        case .cloud: return "Cloud"
        case .auto: return "Auto-Detect"
        }
    }
}

extension StreamProfile {
    var displayName: String {
        switch self {
        case .auto: return "Auto (Sub in Grid / Main Fullscreen)"
        case .main: return "Main (High Resolution)"
        case .sub: return "Sub (Bandwidth Saver)"
        }
    }
}
