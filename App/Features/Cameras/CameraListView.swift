import IPCamsCore
import IPCamsMedia
import IPCamsNetwork
import SwiftUI

/// Camera inventory grouped by tags or dashboards with live connection status, quick TCP probe test,
/// editor sheet, Add Camera wizard, and LAN QR Transfer sheet.
public struct CameraListView: View {
    public enum GroupingMode: String, CaseIterable, Identifiable {
        case tags = "Tags"
        case dashboards = "Dashboards"

        public var id: String { rawValue }
    }

    @Bindable public var container: AppContainer

    @State private var searchText = ""
    @State private var groupingMode: GroupingMode = .tags
    @State private var editingCamera: CameraConfig?
    @State private var cameraPendingDelete: CameraConfig?
    @State private var testingCameraID: UUID?
    @State private var testResultBanner: String?

    public init(container: AppContainer) {
        self.container = container
    }

    private var filteredCameras: [CameraConfig] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return container.cameras }
        return container.cameras.filter { cam in
            cam.name.lowercased().contains(query)
                || cam.homeEndpoint.host.lowercased().contains(query)
                || (cam.vendorId?.lowercased().contains(query) ?? false)
                || cam.tags.contains { $0.lowercased().contains(query) }
        }
    }

    private var groupedSections: [(title: String, cameras: [CameraConfig])] {
        let cams = filteredCameras
        switch groupingMode {
        case .tags:
            var byTag: [String: [CameraConfig]] = [:]
            var untagged: [CameraConfig] = []
            for cam in cams {
                if cam.tags.isEmpty {
                    untagged.append(cam)
                } else {
                    for tag in cam.tags {
                        byTag[tag, default: []].append(cam)
                    }
                }
            }
            var sections = byTag.keys.sorted().map { tag in
                (title: "#\(tag)", cameras: byTag[tag] ?? [])
            }
            if !untagged.isEmpty {
                sections.append((title: "All Cameras", cameras: untagged))
            }
            return sections

        case .dashboards:
            var sections: [(title: String, cameras: [CameraConfig])] = []
            var assignedIDs: Set<UUID> = []
            let camByID = Dictionary(uniqueKeysWithValues: cams.map { ($0.id, $0) })

            for dashboard in container.dashboards {
                let dashCams: [CameraConfig]
                if let tag = dashboard.tagFilter, !tag.isEmpty {
                    dashCams = cams.filter { $0.tags.contains(tag) }
                } else {
                    dashCams = dashboard.cameraIDs.compactMap { camByID[$0] }
                }
                if !dashCams.isEmpty {
                    sections.append((title: dashboard.name, cameras: dashCams))
                    assignedIDs.formUnion(dashCams.map(\.id))
                }
            }

            let unassigned = cams.filter { !assignedIDs.contains($0.id) }
            if !unassigned.isEmpty {
                sections.append((title: sections.isEmpty ? "All Cameras" : "Unassigned", cameras: unassigned))
            }
            return sections
        }
    }

    public var body: some View {
        NavigationStack {
            Group {
                if container.cameras.isEmpty {
                    emptyStateView
                } else {
                    List {
                        if let testResultBanner {
                            Section {
                                HStack {
                                    Image(systemName: "network")
                                        .foregroundStyle(.tint)
                                    Text(testResultBanner)
                                        .font(.caption)
                                    Spacer()
                                    Button("Dismiss") {
                                        self.testResultBanner = nil
                                    }
                                    .font(.caption2)
                                }
                            }
                        }

                        Section {
                            Picker("Group By", selection: $groupingMode) {
                                ForEach(GroupingMode.allCases) { mode in
                                    Text(mode.rawValue).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        ForEach(groupedSections, id: \.title) { section in
                            Section(section.title) {
                                ForEach(section.cameras) { camera in
                                    cameraRow(camera)
                                }
                            }
                        }
                    }
                    .searchable(text: $searchText, prompt: "Search cameras, IPs, or tags")
                }
            }
            .navigationTitle("Cameras")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        container.isPresentingLANTransfer = true
                    } label: {
                        Image(systemName: "qrcode")
                    }
                    .accessibilityLabel("LAN QR Transfer")

                    Button {
                        container.isPresentingAddCamera = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Camera")
                }
            }
            .sheet(isPresented: $container.isPresentingAddCamera) {
                AddCameraWizardView(container: container)
            }
            .sheet(isPresented: $container.isPresentingLANTransfer) {
                LANQRTransferView(container: container)
            }
            .sheet(item: $editingCamera) { camera in
                CameraEditorView(container: container, camera: camera)
            }
            .confirmationDialog(
                "Delete Camera?",
                isPresented: Binding(
                    get: { cameraPendingDelete != nil },
                    set: { if !$0 { cameraPendingDelete = nil } }
                ),
                presenting: cameraPendingDelete
            ) { camera in
                Button("Delete \"\(camera.name)\"", role: .destructive) {
                    Task {
                        try? await container.deleteCamera(id: camera.id)
                    }
                    cameraPendingDelete = nil
                }
                Button("Cancel", role: .cancel) {
                    cameraPendingDelete = nil
                }
            } message: { camera in
                Text("This removes \(camera.name) and its saved Keychain password.")
            }
        }
    }

    // MARK: - Camera Row

    private func cameraRow(_ camera: CameraConfig) -> some View {
        let controller = container.sessionManager.existingController(for: camera.id)
        return Button {
            editingCamera = camera
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(statusColor(for: camera, controller: controller))
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(camera.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if !camera.isEnabled {
                            Text("DISABLED")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.2), in: Capsule())
                        }
                    }

                    Text("\(camera.homeEndpoint.host):\(camera.homeEndpoint.port) • \(camera.protocolMode.displayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let vendor = camera.vendorId, let model = camera.modelId {
                        Text("\(vendor):\(model)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()

                if testingCameraID == camera.id {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                cameraPendingDelete = camera
            } label: {
                Label("Delete", systemImage: "trash")
            }

            Button {
                editingCamera = camera
            } label: {
                Label("Edit", systemImage: "slider.horizontal.3")
            }
            .tint(.blue)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await testConnection(for: camera) }
            } label: {
                Label("Test", systemImage: "antenna.radiowaves.left.and.right")
            }
            .tint(.green)
        }
        .contextMenu {
            Button {
                container.pendingFocusCameraID = camera.id
                container.selectedTab = .live
            } label: {
                Label("Open in Live View", systemImage: "play.rectangle.fill")
            }

            Button {
                Task { await testConnection(for: camera) }
            } label: {
                Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
            }

            Button {
                editingCamera = camera
            } label: {
                Label("Edit Configuration", systemImage: "slider.horizontal.3")
            }

            Divider()

            Button(role: .destructive) {
                cameraPendingDelete = camera
            } label: {
                Label("Delete Camera", systemImage: "trash")
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.metering.center.weighted")
                .font(.system(size: 52))
                .foregroundStyle(.tint)
            Text("No Cameras Configured")
                .font(.title3.weight(.semibold))
            Text("Add cameras using Vendor Templates, ONVIF Auto-Discovery, LAN Scanner, or import via LAN QR Transfer.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            HStack(spacing: 12) {
                Button {
                    container.isPresentingAddCamera = true
                } label: {
                    Label("Add Camera", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    container.isPresentingLANTransfer = true
                } label: {
                    Label("LAN QR Transfer", systemImage: "qrcode")
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private func statusColor(for camera: CameraConfig, controller: CameraSessionController?) -> Color {
        guard camera.isEnabled else { return .gray.opacity(0.5) }
        guard let controller else { return .secondary }
        if controller.metrics.isFresh {
            return .green
        }
        switch controller.connectionState {
        case .connecting, .reconnecting:
            return .orange
        case .failed:
            return .red
        case .idle, .live:
            return .secondary
        }
    }

    private func testConnection(for camera: CameraConfig) async {
        testingCameraID = camera.id
        defer { testingCameraID = nil }

        let resolved = await container.networkResolver.resolveEndpoint(for: camera)
        let start = Date()
        let reachable = await LANScanner.probeTCPPort(
            host: resolved.endpoint.host,
            port: resolved.endpoint.port,
            timeout: 2.0
        )
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)

        if reachable {
            testResultBanner = "\(camera.name): Reachable via \(resolved.route.rawValue.uppercased()) (\(resolved.endpoint.host):\(resolved.endpoint.port)) in \(elapsedMs)ms"
        } else {
            testResultBanner = "\(camera.name): Unreachable at \(resolved.endpoint.host):\(resolved.endpoint.port) (\(resolved.reason))"
        }
    }
}
