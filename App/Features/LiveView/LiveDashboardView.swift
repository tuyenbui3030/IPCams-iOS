import IPCamsCore
import IPCamsMedia
import SwiftUI

/// Live viewer framing & layout density mode persisted across sessions.
public enum LiveViewerDisplayMode: String, CaseIterable, Identifiable {
    case compact16x9
    case fillGrid
    case fitGrid

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .compact16x9: return "Smart 16:9"
        case .fillGrid: return "Fill Screen"
        case .fitGrid: return "Fit Grid"
        }
    }

    public var shortLabel: String {
        switch self {
        case .compact16x9: return "16:9"
        case .fillGrid: return "Fill"
        case .fitGrid: return "Fit"
        }
    }

    public var iconName: String {
        switch self {
        case .compact16x9: return "rectangle.grid.1x2"
        case .fillGrid: return "arrow.up.left.and.arrow.down.right.rectangle"
        case .fitGrid: return "rectangle.inset.filled"
        }
    }
}

/// Multi-camera live dashboard supporting orientation-aware grids, Smart 16:9 portrait packing,
/// immersive landscape/iPad video wall mode, pagination, Sequence mode cycling, and Power-Safe toggling.
public struct LiveDashboardView: View {
    @Bindable public var container: AppContainer

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("ipcams.liveViewerMode") private var viewerModeRaw: String = LiveViewerDisplayMode.compact16x9.rawValue

    @State private var selectedTagFilter: String? = nil
    @State private var fallbackLayout: IPCamsCore.GridLayout = .grid2x2
    @State private var currentPage: Int = 0
    @State private var sequenceEnabled: Bool = false
    @State private var sequenceIntervalSeconds: Int = 10
    @State private var fullscreenCamera: CameraConfig?
    @State private var showAddCameraSheet = false
    @State private var showNewDashboardAlert = false
    @State private var newDashboardName = ""
    @State private var isFloatingToolbarCollapsed = false
    @State private var lastKnownIsPortrait = true

    public init(container: AppContainer) {
        self.container = container
    }

    private var viewerDisplayMode: LiveViewerDisplayMode {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--screenshot-viewer-mode"),
           args.indices.contains(idx + 1),
           let override = LiveViewerDisplayMode(rawValue: args[idx + 1]) {
            return override
        }
        return LiveViewerDisplayMode(rawValue: viewerModeRaw) ?? .compact16x9
    }

    private var shouldHideChrome: Bool {
        verticalSizeClass == .compact || container.isLiveImmersiveMode
    }

    private var activeDashboard: Dashboard? {
        guard let id = container.selectedDashboardID else { return nil }
        return container.dashboards.first(where: { $0.id == id })
    }

    private var currentLayout: IPCamsCore.GridLayout {
        activeDashboard?.layout ?? fallbackLayout
    }

    private var filteredCameras: [CameraConfig] {
        let enabledCameras = container.cameras.filter(\.isEnabled)
        if let tag = selectedTagFilter, !tag.isEmpty {
            return enabledCameras.filter { $0.tags.contains(tag) }
        }
        if let dashboard = activeDashboard {
            if let dashTag = dashboard.tagFilter, !dashTag.isEmpty {
                return enabledCameras.filter { $0.tags.contains(dashTag) }
            }
            if !dashboard.cameraIDs.isEmpty {
                let byID = Dictionary(uniqueKeysWithValues: enabledCameras.map { ($0.id, $0) })
                let ordered = dashboard.cameraIDs.compactMap { byID[$0] }
                return ordered.isEmpty ? enabledCameras : ordered
            }
        }
        return enabledCameras
    }

    private var allTags: [String] {
        let tags = Set(container.cameras.flatMap(\.tags))
        return tags.sorted()
    }

    private var pageCount: Int {
        let perPage = max(1, currentLayout.cellCount)
        return max(1, Int(ceil(Double(filteredCameras.count) / Double(perPage))))
    }

    private func camerasForPage(_ page: Int) -> [CameraConfig] {
        let perPage = max(1, currentLayout.cellCount)
        let clampedPage = min(max(0, page), pageCount - 1)
        let start = clampedPage * perPage
        let end = min(filteredCameras.count, start + perPage)
        guard start < end else { return [] }
        return Array(filteredCameras[start..<end])
    }

    private var compactPortraitCameras: [CameraConfig] {
        let cap = max(currentLayout.cellCount, 12)
        return Array(filteredCameras.prefix(min(filteredCameras.count, cap)))
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !shouldHideChrome {
                    dashboardAndTagBar
                }

                GeometryReader { rootGeo in
                    let isPortrait = rootGeo.size.height > rootGeo.size.width
                    ZStack(alignment: .topTrailing) {
                        if filteredCameras.isEmpty {
                            emptyStateView
                        } else if isPortrait && viewerDisplayMode == .compact16x9 {
                            portraitCompact16x9View
                        } else {
                            pagedOrientationGridView(isPortrait: isPortrait)
                        }

                        if shouldHideChrome {
                            floatingLandscapeChromePill
                        }
                    }
                    .onAppear {
                        lastKnownIsPortrait = isPortrait
                    }
                    .onChange(of: rootGeo.size) { _, newSize in
                        let nextPortrait = newSize.height > newSize.width
                        if nextPortrait != lastKnownIsPortrait {
                            lastKnownIsPortrait = nextPortrait
                            syncVisibleSessions()
                        }
                    }
                }
            }
            .background(Color(red: 0.04, green: 0.05, blue: 0.08).ignoresSafeArea())
            .navigationTitle("Live")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(shouldHideChrome ? .hidden : .visible, for: .navigationBar)
            .toolbar(shouldHideChrome ? .hidden : .visible, for: .tabBar)
            .toolbar {
                if !shouldHideChrome {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        powerSafeBadgeButton
                        sequenceModeButton
                        viewerModeMenu
                        layoutPickerMenu
                        immersiveWallButton
                    }
                }
            }
            .fullScreenCover(item: $fullscreenCamera) { camera in
                FullscreenCameraView(camera: camera, container: container)
            }
            .sheet(isPresented: $showAddCameraSheet) {
                AddCameraWizardView(container: container)
            }
            .alert("Save Dashboard", isPresented: $showNewDashboardAlert) {
                TextField("Dashboard Name", text: $newDashboardName)
                Button("Save") {
                    saveCurrentDashboard()
                }
                Button("Cancel", role: .cancel) {
                    newDashboardName = ""
                }
            } message: {
                Text("Save the current camera selection and \(currentLayout.displayTitle) layout as a reusable dashboard.")
            }
            .onAppear {
                syncDashboardStateFromSelection()
                syncVisibleSessions()
                handlePendingFocusCameraIfNeeded()
            }
            .onChange(of: container.selectedDashboardID) { _, _ in
                currentPage = 0
                syncDashboardStateFromSelection()
                syncVisibleSessions()
            }
            .onChange(of: selectedTagFilter) { _, _ in
                currentPage = 0
                syncVisibleSessions()
            }
            .onChange(of: currentPage) { _, _ in
                syncVisibleSessions()
            }
            .onChange(of: viewerModeRaw) { _, _ in
                currentPage = 0
                syncVisibleSessions()
            }
            .onChange(of: container.cameras) { _, _ in
                if currentPage >= pageCount {
                    currentPage = max(0, pageCount - 1)
                }
                syncVisibleSessions()
                handlePendingFocusCameraIfNeeded()
            }
            .onChange(of: container.pendingFocusCameraID) { _, _ in
                handlePendingFocusCameraIfNeeded()
            }
            .task(id: sequenceTaskKey) {
                guard sequenceEnabled, pageCount > 1 else { return }
                let intervalNs = UInt64(max(2, sequenceIntervalSeconds)) * 1_000_000_000
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: intervalNs)
                    guard !Task.isCancelled else { break }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        currentPage = (currentPage + 1) % pageCount
                    }
                }
            }
        }
    }

    private var sequenceTaskKey: String {
        "\(sequenceEnabled)-\(sequenceIntervalSeconds)-\(pageCount)"
    }

    // MARK: - Top Switcher Bar (Slim)

    private var dashboardAndTagBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                switcherChip(
                    title: "All",
                    icon: "rectangle.grid.2x2",
                    isSelected: container.selectedDashboardID == nil && selectedTagFilter == nil
                ) {
                    selectedTagFilter = nil
                    container.selectedDashboardID = nil
                }

                ForEach(container.dashboards) { dashboard in
                    switcherChip(
                        title: dashboard.name,
                        icon: "square.grid.2x2.fill",
                        isSelected: container.selectedDashboardID == dashboard.id && selectedTagFilter == nil
                    ) {
                        selectedTagFilter = nil
                        container.selectedDashboardID = dashboard.id
                    }
                }

                ForEach(allTags, id: \.self) { tag in
                    switcherChip(
                        title: "#\(tag)",
                        icon: "tag.fill",
                        isSelected: selectedTagFilter == tag
                    ) {
                        selectedTagFilter = tag
                    }
                }

                Button {
                    showNewDashboardAlert = true
                } label: {
                    Label("Save", systemImage: "plus.square.on.square")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .background(Color(red: 0.06, green: 0.08, blue: 0.12))
    }

    private func switcherChip(
        title: String,
        icon: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(title)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isSelected ? Color.accentColor : Color.white.opacity(0.08),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Portrait Smart 16:9 View

    private var portraitCompact16x9View: some View {
        let cameras = compactPortraitCameras
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 3) {
                if currentLayout.isAsymmetric {
                    portraitAsymmetric16x9Content(cameras: cameras)
                } else if currentLayout == .single || currentLayout == .twoVertical {
                    LazyVStack(spacing: 3) {
                        ForEach(cameras) { camera in
                            portrait16x9Tile(camera: camera)
                        }
                    }
                } else {
                    let cols = max(1, currentLayout.portraitColumnCount())
                    let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: cols)
                    LazyVGrid(columns: columns, spacing: 3) {
                        ForEach(cameras) { camera in
                            portrait16x9Tile(camera: camera)
                        }
                    }
                }

                addCameraCompactRow
            }
            .padding(2)
        }
    }

    @ViewBuilder
    private func portraitAsymmetric16x9Content(cameras: [CameraConfig]) -> some View {
        let desiredHeroes = currentLayout == .twoBigEightSmall ? 2 : 1
        let heroCount = min(desiredHeroes, cameras.count)
        let heroes = Array(cameras.prefix(heroCount))
        let remaining = Array(cameras.dropFirst(heroCount))

        ForEach(heroes) { heroCam in
            portrait16x9Tile(camera: heroCam)
        }

        if !remaining.isEmpty {
            let cols = max(2, currentLayout.portraitColumnCount())
            let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 3), count: cols)
            LazyVGrid(columns: gridColumns, spacing: 3) {
                ForEach(remaining) { cam in
                    portrait16x9Tile(camera: cam)
                }
            }
        }
    }

    private func portrait16x9Tile(camera: CameraConfig) -> some View {
        let controller = container.sessionManager.controller(for: camera)
        return CameraTileView(
            camera: camera,
            controller: controller,
            container: container,
            isActiveDisplay: fullscreenCamera?.id != camera.id,
            overrideAspectFill: true,
            onOpenFullscreen: {
                fullscreenCamera = camera
            }
        )
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
    }

    private var addCameraCompactRow: some View {
        Button {
            showAddCameraSheet = true
        } label: {
            Label("Add Camera", systemImage: "plus.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
    }

    // MARK: - Orientation-Adapted Full-Bleed Paged Grid

    private func pagedOrientationGridView(isPortrait: Bool) -> some View {
        let overrideFill = (viewerDisplayMode == .fillGrid)
        return ZStack(alignment: .bottomTrailing) {
            TabView(selection: $currentPage) {
                ForEach(0..<pageCount, id: \.self) { pageIndex in
                    let pageCameras = camerasForPage(pageIndex)
                    GeometryReader { geometry in
                        let bounds = CGRect(origin: .zero, size: geometry.size)
                        let rects = currentLayout.cellRects(in: bounds, spacing: 2, adaptToOrientation: true)
                        ZStack(alignment: .topLeading) {
                            ForEach(Array(rects.enumerated()), id: \.offset) { cellIndex, rect in
                                if cellIndex < pageCameras.count {
                                    let camera = pageCameras[cellIndex]
                                    let controller = container.sessionManager.controller(for: camera)
                                    CameraTileView(
                                        camera: camera,
                                        controller: controller,
                                        container: container,
                                        isActiveDisplay: fullscreenCamera?.id != camera.id,
                                        overrideAspectFill: overrideFill,
                                        onOpenFullscreen: {
                                            fullscreenCamera = camera
                                        }
                                    )
                                    .frame(width: rect.width, height: rect.height)
                                    .position(x: rect.midX, y: rect.midY)
                                } else {
                                    emptySlotPlaceholder
                                        .frame(width: rect.width, height: rect.height)
                                        .position(x: rect.midX, y: rect.midY)
                                }
                            }
                        }
                    }
                    .padding(2)
                    .tag(pageIndex)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            if pageCount > 1 {
                Text("\(currentPage + 1)/\(pageCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.68), in: Capsule())
                    .padding(.trailing, 8)
                    .padding(.bottom, 6)
                    .allowsHitTesting(false)
            }
        }
    }

    private var emptySlotPlaceholder: some View {
        Button {
            showAddCameraSheet = true
        } label: {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.white.opacity(0.03))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                )
                .overlay {
                    Image(systemName: "video.badge.plus")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.18))
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add Camera")
    }

    // MARK: - Floating Landscape / Immersive Chrome Pill

    private var floatingLandscapeChromePill: some View {
        HStack(spacing: 8) {
            if isFloatingToolbarCollapsed {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isFloatingToolbarCollapsed = false
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(8)
                }
                .accessibilityLabel("Expand Controls")
            } else {
                dashboardFilterMenu
                viewerModeMenu
                layoutPickerMenu

                if verticalSizeClass == .compact {
                    Menu {
                        Button {
                            container.selectedTab = .cameras
                        } label: {
                            Label("Cameras", systemImage: "camera.metering.center.weighted")
                        }
                        Button {
                            container.selectedTab = .events
                        } label: {
                            Label("Events", systemImage: "bell.badge.fill")
                        }
                        Button {
                            container.selectedTab = .settings
                        } label: {
                            Label("Settings", systemImage: "gearshape.fill")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .accessibilityLabel("Navigation")
                }

                Button {
                    container.isLiveImmersiveMode.toggle()
                } label: {
                    Image(
                        systemName: container.isLiveImmersiveMode
                            ? "arrow.down.right.and.arrow.up.left"
                            : "viewfinder"
                    )
                    .font(.caption.weight(.semibold))
                }
                .accessibilityLabel(container.isLiveImmersiveMode ? "Exit Immersive Wall" : "Immersive Wall")

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isFloatingToolbarCollapsed = true
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .accessibilityLabel("Collapse Controls")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, isFloatingToolbarCollapsed ? 4 : 11)
        .padding(.vertical, isFloatingToolbarCollapsed ? 2 : 6)
        .background(Material.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
        .overlay(
            Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .padding(.top, 6)
        .padding(.trailing, 8)
    }

    private var dashboardFilterMenu: some View {
        Menu {
            Button {
                selectedTagFilter = nil
                container.selectedDashboardID = nil
            } label: {
                if container.selectedDashboardID == nil && selectedTagFilter == nil {
                    Label("All Cameras", systemImage: "checkmark")
                } else {
                    Text("All Cameras")
                }
            }

            if !container.dashboards.isEmpty {
                Section("Dashboards") {
                    ForEach(container.dashboards) { dashboard in
                        Button {
                            selectedTagFilter = nil
                            container.selectedDashboardID = dashboard.id
                        } label: {
                            if container.selectedDashboardID == dashboard.id && selectedTagFilter == nil {
                                Label(dashboard.name, systemImage: "checkmark")
                            } else {
                                Text(dashboard.name)
                            }
                        }
                    }
                }
            }

            if !allTags.isEmpty {
                Section("Tags") {
                    ForEach(allTags, id: \.self) { tag in
                        Button {
                            selectedTagFilter = tag
                        } label: {
                            if selectedTagFilter == tag {
                                Label("#\(tag)", systemImage: "checkmark")
                            } else {
                                Text("#\(tag)")
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.caption.weight(.semibold))
        }
        .accessibilityLabel("Filter Dashboard")
    }

    // MARK: - Toolbar Controls

    private var powerSafeBadgeButton: some View {
        Button {
            var updated = container.settings
            updated.powerSafeMode.toggle()
            Task {
                try? await container.saveSettings(updated)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: container.settings.powerSafeMode ? "leaf.fill" : "bolt.fill")
                    .font(.caption2)
                if container.settings.powerSafeMode {
                    Text("ECO")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                }
            }
            .foregroundStyle(container.settings.powerSafeMode ? Color.green : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                container.settings.powerSafeMode ? Color.green.opacity(0.16) : Color.white.opacity(0.08),
                in: Capsule()
            )
        }
        .accessibilityLabel("Power-Safe Mode")
    }

    private var sequenceModeButton: some View {
        Button {
            sequenceEnabled.toggle()
            if var dashboard = activeDashboard {
                dashboard.sequenceModeEnabled = sequenceEnabled
                Task { try? await container.saveDashboard(dashboard) }
            }
        } label: {
            Image(systemName: sequenceEnabled ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle")
                .foregroundStyle(sequenceEnabled ? Color.accentColor : Color.white)
        }
        .accessibilityLabel("Sequence Mode")
    }

    private var viewerModeMenu: some View {
        Menu {
            ForEach(LiveViewerDisplayMode.allCases) { mode in
                Button {
                    viewerModeRaw = mode.rawValue
                } label: {
                    if viewerDisplayMode == mode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Label(mode.title, systemImage: mode.iconName)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: viewerDisplayMode.iconName)
                    .font(.caption2)
                Text(viewerDisplayMode.shortLabel)
                    .font(.caption2.weight(.semibold))
            }
        }
        .accessibilityLabel("Viewer Display Mode")
    }

    private var layoutPickerMenu: some View {
        Menu {
            Section("Symmetric Grids") {
                ForEach(IPCamsCore.GridLayout.symmetricCases, id: \.self) { layout in
                    layoutMenuButton(layout)
                }
            }
            Section("Asymmetric Grids") {
                ForEach(IPCamsCore.GridLayout.asymmetricCases, id: \.self) { layout in
                    layoutMenuButton(layout)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.grid.2x2")
                Text(currentLayout.shortBadge)
                    .font(.caption.weight(.semibold))
            }
        }
    }

    private var immersiveWallButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                container.isLiveImmersiveMode.toggle()
            }
        } label: {
            Image(systemName: "viewfinder")
                .foregroundStyle(container.isLiveImmersiveMode ? Color.accentColor : Color.white)
        }
        .accessibilityLabel("Immersive Video Wall")
    }

    private func layoutMenuButton(_ layout: IPCamsCore.GridLayout) -> some View {
        Button {
            applyLayout(layout)
        } label: {
            if layout == currentLayout {
                Label("\(layout.displayTitle) (\(layout.cellCount) cams)", systemImage: "checkmark")
            } else {
                Text("\(layout.displayTitle) (\(layout.cellCount) cams)")
            }
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "video.square.fill")
                .font(.system(size: 56))
                .foregroundStyle(.tint)
            Text("No Active Cameras")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Text("Add an IP camera via ONVIF, LAN Scan, Vendor Database, or try a public demo feed.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)

            HStack(spacing: 12) {
                Button {
                    showAddCameraSheet = true
                } label: {
                    Label("Add Camera", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    Task { await addQuickDemoCamera() }
                } label: {
                    Label("Demo Camera", systemImage: "sparkles.tv")
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions & Session Sync

    private func saveCurrentDashboard() {
        let trimmed = newDashboardName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let dashboard = Dashboard(
            name: trimmed,
            tagFilter: selectedTagFilter,
            layout: currentLayout,
            cameraIDs: filteredCameras.map(\.id),
            sequenceModeEnabled: sequenceEnabled,
            sequenceIntervalSeconds: sequenceIntervalSeconds
        )
        newDashboardName = ""
        Task {
            try? await container.saveDashboard(dashboard)
            container.selectedDashboardID = dashboard.id
        }
    }

    private func applyLayout(_ layout: IPCamsCore.GridLayout) {
        fallbackLayout = layout
        currentPage = 0
        if var dashboard = activeDashboard {
            dashboard.layout = layout
            Task { try? await container.saveDashboard(dashboard) }
        }
        syncVisibleSessions()
    }

    private func syncDashboardStateFromSelection() {
        if let dashboard = activeDashboard {
            fallbackLayout = dashboard.layout
            sequenceEnabled = dashboard.sequenceModeEnabled
            sequenceIntervalSeconds = dashboard.sequenceIntervalSeconds
        }
    }

    private func syncVisibleSessions() {
        let visible: [CameraConfig]
        if lastKnownIsPortrait && viewerDisplayMode == .compact16x9 {
            visible = compactPortraitCameras
        } else {
            visible = camerasForPage(currentPage)
        }
        let visibleIDs = visible.map(\.id)
        for cam in visible {
            container.sessionManager.startSession(for: cam, gridTileCount: visible.count)
        }
        container.sessionManager.setGridTileCount(visible.count, for: visibleIDs)

        let activeSet = Set(visibleIDs)
        Task {
            await container.sessionManager.stopAllUnused(activeCameraIDs: activeSet)
        }
    }

    private func handlePendingFocusCameraIfNeeded() {
        guard let focusID = container.pendingFocusCameraID,
              let target = container.cameras.first(where: { $0.id == focusID }) else {
            return
        }
        container.pendingFocusCameraID = nil
        fullscreenCamera = target
    }

    private func addQuickDemoCamera() async {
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
        try? await container.saveCamera(demo, password: nil)
    }
}

// MARK: - GridLayout UI Presentation Helpers

extension IPCamsCore.GridLayout {
    static var symmetricCases: [IPCamsCore.GridLayout] {
        [
            .single, .twoVertical, .twoHorizontal, .three,
            .grid2x2, .grid2x3, .grid3x2, .grid3x3,
            .grid2x4, .grid2x5, .grid3x4, .grid3x5,
            .grid3x6, .grid4x4, .grid5x5
        ]
    }

    static var asymmetricCases: [IPCamsCore.GridLayout] {
        [
            .oneBigFourSmall, .oneBigFiveSmall, .oneBigTwelveSmall,
            .twoBigEightSmall, .threeBigFourSmall
        ]
    }

    var shortBadge: String {
        switch self {
        case .single: return "1"
        case .twoVertical: return "2"
        case .twoHorizontal: return "2h"
        case .three: return "3"
        case .grid2x2: return "2×2"
        case .grid2x3: return "2×3"
        case .grid3x2: return "3×2"
        case .grid3x3: return "3×3"
        case .grid2x4: return "2×4"
        case .grid2x5: return "2×5"
        case .grid3x4: return "3×4"
        case .grid3x5: return "3×5"
        case .grid3x6: return "3×6"
        case .grid4x4: return "4×4"
        case .grid5x5: return "5×5"
        case .oneBigFourSmall: return "1b4s"
        case .oneBigFiveSmall: return "1b5s"
        case .oneBigTwelveSmall: return "1b12s"
        case .twoBigEightSmall: return "2b8s"
        case .threeBigFourSmall: return "3b4s"
        }
    }

    var displayTitle: String {
        switch self {
        case .single: return "1 (Single)"
        case .twoVertical: return "2 (Vertical)"
        case .twoHorizontal: return "2h (Side-by-Side)"
        case .three: return "3 (1 Top + 2 Bottom)"
        case .grid2x2: return "2×2 Grid"
        case .grid2x3: return "2×3 Grid"
        case .grid3x2: return "3×2 Grid"
        case .grid3x3: return "3×3 Grid"
        case .grid2x4: return "2×4 Grid"
        case .grid2x5: return "2×5 Grid"
        case .grid3x4: return "3×4 Grid"
        case .grid3x5: return "3×5 Grid"
        case .grid3x6: return "3×6 Grid"
        case .grid4x4: return "4×4 Grid"
        case .grid5x5: return "5×5 Grid"
        case .oneBigFourSmall: return "1 Big + 4 Small (1b4s)"
        case .oneBigFiveSmall: return "1 Big + 5 Small (1b5s)"
        case .oneBigTwelveSmall: return "1 Big + 12 Small (1b12s)"
        case .twoBigEightSmall: return "2 Big + 8 Small (2b8s)"
        case .threeBigFourSmall: return "3 Big + 4 Small (3b4s)"
        }
    }
}
