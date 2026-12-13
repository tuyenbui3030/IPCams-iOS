import Darwin
import IPCamsCore
import IPCamsNetwork
import SwiftUI

/// 4-mode camera onboarding wizard: Vendor Database, Generic URL, ONVIF Auto-Discovery, LAN Scanner,
/// plus Quick Add Demo Camera.
public struct AddCameraWizardView: View {
    public enum WizardMode: String, CaseIterable, Identifiable {
        case vendor = "Vendor"
        case url = "URL"
        case onvif = "ONVIF"
        case lanScan = "LAN Scan"

        public var id: String { rawValue }
    }

    public let container: AppContainer
    @Environment(\.dismiss) private var dismiss

    @State private var selectedMode: WizardMode = .vendor
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isSaving = false

    // Mode A: Vendor Database
    @State private var vendorSearchText = ""
    @State private var selectedVendorID: String?
    @State private var selectedModelID: String?
    @State private var vendorCameraName = ""
    @State private var vendorHost = ""
    @State private var vendorPort = 554
    @State private var vendorChannel = "1"
    @State private var vendorUsername = "admin"
    @State private var vendorPassword = ""

    // Mode B: Generic URL
    @State private var genericURLString = ""
    @State private var genericCameraName = ""
    @State private var genericUsername = ""
    @State private var genericPassword = ""
    @State private var genericProtocol: CameraProtocol = .auto
    @State private var genericTLSPolicy: TLSPolicy = .modernStrict

    // Mode C: ONVIF Auto-Discovery
    @State private var isDiscoveringONVIF = false
    @State private var discoveredONVIFDevices: [ONVIFDiscoveredDevice] = []
    @State private var onvifTask: Task<Void, Never>?
    @State private var selectedONVIFDevice: ONVIFDiscoveredDevice?
    @State private var onvifUsername = "admin"
    @State private var onvifPassword = ""
    @State private var isProbingONVIFDevice = false

    // Mode D: LAN Scanner
    @State private var scanStartIP = "192.168.1.1"
    @State private var scanEndIP = "192.168.1.254"
    @State private var scanPortsText = "80, 554, 8000, 8080, 8899, 8554, 443"
    @State private var isScanningLAN = false
    @State private var scanScannedCount = 0
    @State private var scanTotalCount = 0
    @State private var discoveredHosts: [DiscoveredHost] = []
    @State private var lanScanTask: Task<Void, Never>?

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Mode", selection: $selectedMode) {
                    ForEach(WizardMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.green)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }

                Group {
                    switch selectedMode {
                    case .vendor:
                        vendorDatabaseView
                    case .url:
                        genericURLView
                    case .onvif:
                        onvifDiscoveryView
                    case .lanScan:
                        lanScannerView
                    }
                }
            }
            .navigationTitle("Add Camera")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await quickAddDemoCamera() }
                    } label: {
                        Label("Demo", systemImage: "sparkles.tv")
                    }
                    .disabled(isSaving)
                }
            }
            .onAppear {
                prefillLocalSubnetIfNeeded()
                consumePendingRTSPURLIfNeeded()
            }
            .onDisappear {
                onvifTask?.cancel()
                lanScanTask?.cancel()
            }
            .sheet(item: $selectedONVIFDevice) { device in
                onvifAddSheet(for: device)
            }
        }
    }

    // MARK: - (a) Vendor Database

    private struct VendorModelOption: Identifiable {
        let vendor: VendorDefinition
        let model: CameraModelTemplate
        var id: String { "\(vendor.id):\(model.id)" }
    }

    private var filteredVendorModels: [VendorModelOption] {
        let query = vendorSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var results: [VendorModelOption] = []
        for vendor in container.vendorCatalog.allVendors() {
            for model in vendor.models {
                if query.isEmpty
                    || vendor.displayName.lowercased().contains(query)
                    || model.displayName.lowercased().contains(query)
                    || model.id.lowercased().contains(query) {
                    results.append(VendorModelOption(vendor: vendor, model: model))
                }
            }
        }
        return results
    }

    private var resolvedSelectedTemplate: CameraModelTemplate? {
        guard let vendorID = selectedVendorID, let modelID = selectedModelID else { return nil }
        return try? container.vendorCatalog.resolveModel(vendorID: vendorID, modelID: modelID)
    }

    private var vendorDatabaseView: some View {
        Form {
            Section("Select Brand & Model") {
                TextField("Search vendor or model (Hikvision, Reolink, Tapo...)", text: $vendorSearchText)
                    .autocorrectionDisabled()

                if let resolved = resolvedSelectedTemplate,
                   let vID = selectedVendorID,
                   let mID = selectedModelID {
                    let vendorName = container.vendorCatalog.vendor(id: vID)?.displayName ?? vID
                    let extra = container.vendorExtrasByCompositeKey["\(vID):\(mID)"]

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(vendorName) — \(resolved.displayName)")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Button("Change") {
                                selectedVendorID = nil
                                selectedModelID = nil
                            }
                            .font(.caption)
                        }

                        if let basedOn = resolved.basedOn {
                            Text("Inherits from \(basedOn)")
                                .font(.caption2)
                                .foregroundStyle(.tint)
                        }
                        if let rtsp = resolved.rtsp {
                            Text("Main: \(rtsp)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let rtsp2 = resolved.rtsp2 {
                            Text("Sub: \(rtsp2)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let notes = extra?.notes {
                            Text(notes)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(filteredVendorModels.prefix(40)) { item in
                        Button {
                            selectVendorModel(vendor: item.vendor, model: item.model)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(item.vendor.displayName) — \(item.model.displayName)")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                if let basedOn = item.model.basedOn {
                                    Text("basedOn: \(basedOn)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            if selectedVendorID != nil && selectedModelID != nil {
                Section("Connection Details") {
                    TextField("Camera Name", text: $vendorCameraName)
                    TextField("Host / IP (e.g. 192.168.1.50)", text: $vendorHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    HStack {
                        Text("Port")
                        Spacer()
                        TextField("554", value: $vendorPort, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }

                    TextField("Channel", text: $vendorChannel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Username", text: $vendorUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("Password", text: $vendorPassword)
                }

                Section {
                    Button {
                        Task { await addFromVendorTemplate() }
                    } label: {
                        HStack {
                            Spacer()
                            Label("Add Camera", systemImage: "plus.circle.fill")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(isSaving || vendorHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func selectVendorModel(vendor: VendorDefinition, model: CameraModelTemplate) {
        selectedVendorID = vendor.id
        selectedModelID = model.id

        let resolved = (try? container.vendorCatalog.resolveModel(vendorID: vendor.id, modelID: model.id)) ?? model
        let extra = container.vendorExtrasByCompositeKey["\(vendor.id):\(model.id)"]

        if vendorCameraName.isEmpty {
            vendorCameraName = "\(vendor.displayName) \(resolved.displayName)"
        }
        vendorPort = resolved.defaultPort ?? 554
        vendorChannel = extra?.defaultChannel ?? "1"
    }

    private func addFromVendorTemplate() async {
        guard let vendorID = selectedVendorID, let modelID = selectedModelID else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let trimmedHost = vendorHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = vendorCameraName.trimmingCharacters(in: .whitespacesAndNewlines)
        let extra = container.vendorExtrasByCompositeKey["\(vendorID):\(modelID)"]
        let trimmedChannel = vendorChannel.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = VendorPlaceholderValues(
            username: vendorUsername.isEmpty ? nil : vendorUsername,
            password: vendorPassword.isEmpty ? nil : vendorPassword,
            channel: nil,
            host: trimmedHost,
            port: vendorPort,
            extra: trimmedChannel.isEmpty ? [:] : ["CHANNEL": trimmedChannel],
            urlEncodeCredentials: true
        )

        do {
            var config = try container.vendorCatalog.makeCameraConfig(
                vendorID: vendorID,
                modelID: modelID,
                name: trimmedName.isEmpty ? trimmedHost : trimmedName,
                homeEndpoint: NetworkEndpoint(host: trimmedHost, port: vendorPort),
                values: values
            )
            if let extra {
                config.authMethod = extra.authMethod
            }
            try await container.saveCamera(config, password: vendorPassword.isEmpty ? nil : vendorPassword)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - (b) Generic URL

    private var genericURLView: some View {
        Form {
            Section("Stream URL") {
                TextField("rtsp://user:pass@192.168.1.50:554/stream1", text: $genericURLString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                Text("Supports RTSP, RTSPS, HTTP, HTTPS, MJPEG, and HLS (.m3u8) URLs.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("Overrides (Optional)") {
                TextField("Camera Name", text: $genericCameraName)
                Picker("Protocol", selection: $genericProtocol) {
                    ForEach(CameraProtocol.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                TextField("Username (if not in URL)", text: $genericUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password (if not in URL)", text: $genericPassword)

                Picker("TLS Policy", selection: $genericTLSPolicy) {
                    Text("Modern Strict").tag(TLSPolicy.modernStrict)
                    Text("Allow Self-Signed").tag(TLSPolicy.allowSelfSigned)
                    Text("Legacy").tag(TLSPolicy.legacy)
                }
            }

            Section {
                Button {
                    Task { await addFromGenericURL() }
                } label: {
                    HStack {
                        Spacer()
                        Label("Add Stream", systemImage: "link.badge.plus")
                            .font(.headline)
                        Spacer()
                    }
                }
                .disabled(isSaving || genericURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func addFromGenericURL() async {
        errorMessage = nil
        let raw = genericURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: raw),
              let host = components.host, !host.isEmpty else {
            errorMessage = "Please enter a valid URL with a host (e.g. rtsp://192.168.1.50/stream1)."
            return
        }

        isSaving = true
        defer { isSaving = false }

        let scheme = (components.scheme ?? "rtsp").lowercased()
        let useTLS = scheme == "rtsps" || scheme == "https"
        let defaultPort: Int
        switch scheme {
        case "rtsps": defaultPort = 322
        case "https": defaultPort = 443
        case "http": defaultPort = 80
        default: defaultPort = 554
        }
        let port = components.port ?? defaultPort

        var pathWithQuery = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery, !query.isEmpty {
            pathWithQuery += "?\(query)"
        }

        let resolvedProto: CameraProtocol
        if genericProtocol != .auto {
            resolvedProto = genericProtocol
        } else {
            let lowerPath = pathWithQuery.lowercased()
            if scheme == "rtsp" || scheme == "rtsps" {
                resolvedProto = .rtspTCP
            } else if lowerPath.contains(".m3u8") || lowerPath.contains(".mpd") {
                resolvedProto = .httpVideo
            } else if lowerPath.contains("snap") || lowerPath.hasSuffix(".jpg") || lowerPath.hasSuffix(".jpeg") {
                resolvedProto = .snapshotJPEG
            } else if scheme == "http" || scheme == "https" {
                resolvedProto = .mjpegPush
            } else {
                resolvedProto = .auto
            }
        }

        let finalUser = genericUsername.isEmpty ? components.user : genericUsername
        let finalPass = genericPassword.isEmpty ? components.password : genericPassword
        let trimmedName = genericCameraName.trimmingCharacters(in: .whitespacesAndNewlines)

        let config = CameraConfig(
            name: trimmedName.isEmpty ? host : trimmedName,
            protocolMode: resolvedProto,
            streamProfile: .main,
            authMethod: (finalUser?.isEmpty == false) ? .digest : .none,
            tlsPolicy: genericTLSPolicy,
            homeEndpoint: NetworkEndpoint(host: host, port: port, path: pathWithQuery, useTLS: useTLS),
            mainStreamPath: pathWithQuery,
            snapshotPath: resolvedProto == .snapshotJPEG ? pathWithQuery : nil,
            username: finalUser
        )

        do {
            try await container.saveCamera(config, password: finalPass)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - (c) ONVIF Auto-Discovery

    private var onvifDiscoveryView: some View {
        List {
            Section {
                Button {
                    startONVIFDiscovery()
                } label: {
                    HStack {
                        if isDiscoveringONVIF {
                            ProgressView()
                                .padding(.trailing, 6)
                            Text("Scanning LAN via WS-Discovery...")
                        } else {
                            Label("Discover ONVIF Cameras", systemImage: "dot.radiowaves.left.and.right")
                        }
                        Spacer()
                    }
                }
            } footer: {
                Text("Broadcasts WS-Discovery UDP multicast probes (239.255.255.250:3702) for ONVIF Profile S/G devices.")
            }

            Section("Discovered Devices (\(discoveredONVIFDevices.count))") {
                if discoveredONVIFDevices.isEmpty && !isDiscoveringONVIF {
                    Text("No ONVIF devices discovered yet. Tap Discover above.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(discoveredONVIFDevices) { device in
                        Button {
                            selectedONVIFDevice = device
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(device.name ?? device.hardware ?? device.host ?? "ONVIF Camera")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text([device.manufacturer, device.primaryServiceURL?.absoluteString].compactMap { $0 }.joined(separator: " • "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "plus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
        }
    }

    private func startONVIFDiscovery() {
        onvifTask?.cancel()
        discoveredONVIFDevices = []
        errorMessage = nil
        isDiscoveringONVIF = true

        onvifTask = Task {
            let service = ONVIFDiscoveryService()
            do {
                for try await device in service.discover(timeout: 4.0) {
                    if !discoveredONVIFDevices.contains(where: { $0.id == device.id }) {
                        discoveredONVIFDevices.append(device)
                    }
                }
            } catch {
                errorMessage = "ONVIF discovery error: \(error.localizedDescription)"
            }
            isDiscoveringONVIF = false
        }
    }

    private func onvifAddSheet(for device: ONVIFDiscoveredDevice) -> some View {
        NavigationStack {
            Form {
                Section("ONVIF Device") {
                    LabeledContent("Host", value: device.host ?? "Unknown")
                    LabeledContent("Port", value: "\(device.port ?? 80)")
                    if let mfr = device.manufacturer {
                        LabeledContent("Manufacturer", value: mfr)
                    }
                    if let hw = device.hardware {
                        LabeledContent("Model", value: hw)
                    }
                }

                Section("Credentials (if required)") {
                    TextField("Username", text: $onvifUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $onvifPassword)
                }

                Section {
                    Button {
                        Task { await probeAndAddONVIFDevice(device) }
                    } label: {
                        HStack {
                            Spacer()
                            if isProbingONVIFDevice {
                                ProgressView()
                                    .padding(.trailing, 6)
                                Text("Fetching Profiles & Stream URIs...")
                            } else {
                                Label("Fetch Profiles & Add Camera", systemImage: "checkmark.circle.fill")
                                    .font(.headline)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isProbingONVIFDevice || device.primaryServiceURL == nil)
                }
            }
            .navigationTitle("Add ONVIF Camera")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { selectedONVIFDevice = nil }
                }
            }
        }
    }

    private func probeAndAddONVIFDevice(_ device: ONVIFDiscoveredDevice) async {
        guard let serviceURL = device.primaryServiceURL else { return }
        isProbingONVIFDevice = true
        errorMessage = nil
        defer { isProbingONVIFDevice = false }

        let user = onvifUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let client = ONVIFClient(
            deviceServiceURL: serviceURL,
            username: user.isEmpty ? nil : user,
            password: onvifPassword.isEmpty ? nil : onvifPassword
        )

        do {
            let info = try? await client.getDeviceInformation()
            let profiles = try await client.getProfiles()
            guard let mainProfile = profiles.first else {
                errorMessage = "ONVIF device returned no media profiles."
                return
            }

            let mainURI = try await client.getStreamUri(profileToken: mainProfile.token, transport: .rtspOverTCP)
            let subURI: ONVIFMediaURI?
            if profiles.count > 1 {
                subURI = try? await client.getStreamUri(profileToken: profiles[1].token, transport: .rtspOverTCP)
            } else {
                subURI = nil
            }
            let snapURI = try? await client.getSnapshotUri(profileToken: mainProfile.token)

            let streamHost = mainURI.uri.host ?? device.host ?? ""
            let streamPort = mainURI.uri.port ?? 554
            let mainPath = pathAndQuery(from: mainURI.uri)
            let subPath = subURI.map { pathAndQuery(from: $0.uri) }
            let snapPath = snapURI?.uri.absoluteString

            let displayName = [info?.manufacturer ?? device.manufacturer, info?.model ?? device.hardware ?? device.name]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " ")

            let config = CameraConfig(
                name: displayName.isEmpty ? streamHost : displayName,
                vendorId: "Generic",
                modelId: "ONVIF",
                protocolMode: .rtspTCP,
                streamProfile: subPath != nil ? .auto : .main,
                authMethod: user.isEmpty ? .none : .digest,
                homeEndpoint: NetworkEndpoint(
                    host: streamHost,
                    port: streamPort,
                    path: mainPath,
                    useTLS: mainURI.uri.scheme?.lowercased() == "rtsps"
                ),
                mainStreamPath: mainPath,
                subStreamPath: subPath,
                snapshotPath: snapPath,
                username: user.isEmpty ? nil : user,
                ptz: PTZSettings(supported: profiles.contains { $0.ptzNodeToken != nil }),
                audioEnabled: mainProfile.hasAudio
            )

            try await container.saveCamera(config, password: onvifPassword.isEmpty ? nil : onvifPassword)
            selectedONVIFDevice = nil
            dismiss()
        } catch {
            errorMessage = "ONVIF setup failed: \(error.localizedDescription)"
        }
    }

    // MARK: - (d) LAN Scanner

    private var lanScannerView: some View {
        List {
            Section("IP Range & Ports") {
                HStack {
                    Text("Start IP")
                    Spacer()
                    TextField("192.168.1.1", text: $scanStartIP)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                HStack {
                    Text("End IP")
                    Spacer()
                    TextField("192.168.1.254", text: $scanEndIP)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                TextField("Ports (comma-separated)", text: $scanPortsText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    if isScanningLAN {
                        lanScanTask?.cancel()
                        isScanningLAN = false
                    } else {
                        startLANScan()
                    }
                } label: {
                    HStack {
                        Label(
                            isScanningLAN ? "Stop Scan" : "Scan LAN",
                            systemImage: isScanningLAN ? "stop.circle.fill" : "network"
                        )
                        .foregroundStyle(isScanningLAN ? Color.red : Color.accentColor)
                        Spacer()
                        if isScanningLAN && scanTotalCount > 0 {
                            Text("\(scanScannedCount)/\(scanTotalCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if isScanningLAN && scanTotalCount > 0 {
                    ProgressView(value: Double(scanScannedCount), total: Double(scanTotalCount))
                }
            }

            Section("Discovered Hosts (\(discoveredHosts.count))") {
                if discoveredHosts.isEmpty {
                    Text(isScanningLAN ? "Scanning hosts..." : "Run a LAN scan to find cameras and NVRs.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(discoveredHosts) { host in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.ipAddress)
                                        .font(.headline.monospaced())
                                    let vendorLabel = host.services.compactMap(\.vendorHint).first
                                    if let vendorLabel {
                                        Text(vendorLabel)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tint)
                                    }
                                    Text("Ports: \(host.openPorts.map(String.init).joined(separator: ", "))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Add") {
                                    Task { await addFromScannedHost(host) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }

                            ForEach(host.advisories, id: \.self) { advisory in
                                Label(advisory.summary, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func startLANScan() {
        errorMessage = nil
        let range: IPv4Range
        do {
            range = try IPv4Range(startIP: scanStartIP, endIP: scanEndIP)
        } catch {
            errorMessage = "Invalid IPv4 range: \(error.localizedDescription)"
            return
        }

        let parsedPorts = scanPortsText
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { (1...65535).contains($0) }

        let config = LANScanConfiguration(
            range: range,
            ports: parsedPorts.isEmpty ? LANScanConfiguration.defaultCameraPorts : parsedPorts
        )

        discoveredHosts = []
        scanScannedCount = 0
        scanTotalCount = range.count
        isScanningLAN = true

        lanScanTask?.cancel()
        lanScanTask = Task {
            let scanner = LANScanner()
            for await event in scanner.scan(configuration: config) {
                switch event {
                case .hostDiscovered(let host):
                    discoveredHosts.append(host)
                case .progress(let scanned, let total):
                    scanScannedCount = scanned
                    scanTotalCount = total
                case .completed:
                    isScanningLAN = false
                }
            }
            isScanningLAN = false
        }
    }

    private func addFromScannedHost(_ host: DiscoveredHost) async {
        let rtspService = host.services.first(where: { $0.protocolHint == .rtsp })
        let httpService = host.services.first(where: { $0.protocolHint == .http || $0.protocolHint == .https || $0.protocolHint == .onvif })
        let preferredPort = rtspService?.port ?? httpService?.port ?? host.openPorts.first ?? 554
        let isRTSP = rtspService != nil || preferredPort == 554 || preferredPort == 8554
        let isTLS = preferredPort == 443
        let vendorHint = host.services.compactMap(\.vendorHint).first

        let config = CameraConfig(
            name: vendorHint.map { "\($0) (\(host.ipAddress))" } ?? host.ipAddress,
            protocolMode: isRTSP ? .rtspTCP : .mjpegPush,
            streamProfile: .auto,
            authMethod: .digest,
            tlsPolicy: isTLS ? .allowSelfSigned : .modernStrict,
            homeEndpoint: NetworkEndpoint(host: host.ipAddress, port: preferredPort, useTLS: isTLS),
            mainStreamPath: isRTSP ? "/stream1" : "/videostream.cgi"
        )

        do {
            try await container.saveCamera(config, password: nil)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Quick Add Demo Camera & Deep-Link Prefill

    private func quickAddDemoCamera() async {
        isSaving = true
        defer { isSaving = false }
        let demo = CameraConfig(
            name: "Demo HLS Stream",
            vendorId: "Demo",
            modelId: "PublicStream",
            protocolMode: .httpVideo,
            streamProfile: .main,
            authMethod: .none,
            tlsPolicy: .modernStrict,
            homeEndpoint: NetworkEndpoint(
                host: "test-streams.mux.dev",
                port: 443,
                path: "/x36xhzz/x36xhzz.m3u8",
                useTLS: true
            ),
            mainStreamPath: "/x36xhzz/x36xhzz.m3u8",
            tags: ["Demo"]
        )
        do {
            try await container.saveCamera(demo, password: nil)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func consumePendingRTSPURLIfNeeded() {
        if let pendingURL = container.pendingRTSPURL {
            genericURLString = pendingURL.absoluteString
            selectedMode = .url
            container.pendingRTSPURL = nil
        }
    }

    private func prefillLocalSubnetIfNeeded() {
        guard let subnet = Self.detectLocalIPv4Slash24() else { return }
        scanStartIP = subnet.start
        scanEndIP = subnet.end
    }

    private static func detectLocalIPv4Slash24() -> (start: String, end: String)? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { Darwin.freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                if name.hasPrefix("en") {
                    let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let hostOrder = UInt32(bigEndian: sin.sin_addr.s_addr)
                    let network = hostOrder & 0xFFFFFF00
                    return (
                        IPv4Range.formatIPv4(network | 1),
                        IPv4Range.formatIPv4(network | 254)
                    )
                }
            }
            cursor = current.pointee.ifa_next
        }
        return nil
    }

    private func pathAndQuery(from url: URL) -> String {
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }
        return path
    }
}
