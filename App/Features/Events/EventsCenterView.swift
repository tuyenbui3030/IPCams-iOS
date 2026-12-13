import IPCamsCore
import SwiftUI
import UIKit

enum EventsPresentation {
    static let primaryFilterKinds: [EventKind] = [
        .motion, .person, .pet, .vehicle, .face, .sound, .doorbell, .manualRecording, .system
    ]

    static func label(for kind: EventKind) -> String {
        switch kind {
        case .motion: return "Motion"
        case .person: return "Person"
        case .pet: return "Pet"
        case .vehicle: return "Vehicle"
        case .face: return "Face"
        case .sound: return "Sound"
        case .doorbell: return "Doorbell"
        case .manualRecording: return "Manual"
        case .system: return "System"
        }
    }

    static func iconName(for kind: EventKind) -> String {
        switch kind {
        case .motion: return "figure.walk.motion"
        case .person: return "person.fill"
        case .pet: return "pawprint.fill"
        case .vehicle: return "car.fill"
        case .face: return "face.smiling.fill"
        case .sound: return "waveform"
        case .doorbell: return "bell.fill"
        case .manualRecording: return "record.circle.fill"
        case .system: return "gearshape.fill"
        }
    }

    static func color(for kind: EventKind) -> Color {
        switch kind {
        case .motion: return .blue
        case .person: return .green
        case .pet: return .orange
        case .vehicle: return .cyan
        case .face: return .purple
        case .sound: return .pink
        case .doorbell: return .yellow
        case .manualRecording: return .red
        case .system: return .gray
        }
    }

    static func label(for source: EventSource) -> String {
        switch source {
        case .local: return "Local"
        case .onvifProfileG: return "ONVIF Profile G"
        case .sdCard: return "SD Card"
        case .cloud: return "Cloud"
        }
    }

    static func shortLabel(for source: EventSource) -> String {
        switch source {
        case .local: return "Local"
        case .onvifProfileG: return "Profile G"
        case .sdCard: return "SD Card"
        case .cloud: return "Cloud"
        }
    }

    static func iconName(for source: EventSource) -> String {
        switch source {
        case .local: return "internaldrive.fill"
        case .onvifProfileG: return "server.rack"
        case .sdCard: return "sdcard.fill"
        case .cloud: return "icloud.fill"
        }
    }

    static func color(for source: EventSource) -> Color {
        switch source {
        case .local: return .indigo
        case .onvifProfileG: return .teal
        case .sdCard: return .mint
        case .cloud: return .skyBlueFallback
        }
    }

    static func recordingsRootURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("IPCams", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    static func resolveLocalVideoURL(for event: CameraEvent) -> URL? {
        guard let rawPath = event.videoPath, !rawPath.isEmpty else { return nil }
        let directURL = URL(fileURLWithPath: rawPath)
        if FileManager.default.fileExists(atPath: directURL.path) {
            return directURL
        }
        let root = recordingsRootURL()
        let cameraScopedURL = root
            .appendingPathComponent(event.cameraID.uuidString, isDirectory: true)
            .appendingPathComponent(rawPath)
        if FileManager.default.fileExists(atPath: cameraScopedURL.path) {
            return cameraScopedURL
        }
        let relativeURL = root.appendingPathComponent(rawPath)
        if FileManager.default.fileExists(atPath: relativeURL.path) {
            return relativeURL
        }
        return nil
    }

    static func resolveThumbnailImage(for event: CameraEvent) -> UIImage? {
        guard let rawPath = event.thumbnailPath, !rawPath.isEmpty else { return nil }
        if FileManager.default.fileExists(atPath: rawPath),
           let image = UIImage(contentsOfFile: rawPath) {
            return image
        }
        let root = recordingsRootURL()
        let cameraScopedURL = root
            .appendingPathComponent(event.cameraID.uuidString, isDirectory: true)
            .appendingPathComponent(rawPath)
        if FileManager.default.fileExists(atPath: cameraScopedURL.path) {
            return UIImage(contentsOfFile: cameraScopedURL.path)
        }
        let relativeURL = root.appendingPathComponent(rawPath)
        if FileManager.default.fileExists(atPath: relativeURL.path) {
            return UIImage(contentsOfFile: relativeURL.path)
        }
        return nil
    }

    static func formattedDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        if mins > 0 {
            return String(format: "%d:%02d", mins, secs)
        }
        return "\(secs)s"
    }
}

private extension Color {
    static let skyBlueFallback = Color(red: 0.35, green: 0.68, blue: 0.98)
}

private struct EventSharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

private struct EventActivityViewController: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

public struct EventsCenterView: View {
    public enum DisplayMode: String, CaseIterable, Identifiable {
        case list = "List"
        case timeline = "Timeline"

        public var id: String { rawValue }
    }

    private enum DateRangePreset: String, CaseIterable, Identifiable {
        case all = "All Dates"
        case today = "Today"
        case last24Hours = "Last 24h"
        case last7Days = "Last 7 Days"
        case custom = "Custom"

        var id: String { rawValue }
    }

    private let container: AppContainer

    @State private var displayMode: DisplayMode = .list
    @State private var selectedKinds: Set<EventKind> = []
    @State private var selectedSources: Set<EventSource> = []
    @State private var selectedCameraID: UUID?
    @State private var pinnedOnly: Bool = false
    @State private var datePreset: DateRangePreset = .all
    @State private var customStartDate: Date = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
    @State private var customEndDate: Date = Date()
    @State private var showingCustomDateSheet: Bool = false

    @State private var selectedEventForPlayback: CameraEvent?
    @State private var sharePayload: EventSharePayload?
    @State private var errorMessage: String?

    public init(container: AppContainer) {
        self.container = container
    }

    private var activeDateRange: ClosedRange<Date>? {
        let now = Date()
        let calendar = Calendar.current
        switch datePreset {
        case .all:
            return nil
        case .today:
            let start = calendar.startOfDay(for: now)
            return start ... now
        case .last24Hours:
            let start = calendar.date(byAdding: .hour, value: -24, to: now) ?? now.addingTimeInterval(-86_400)
            return start ... now
        case .last7Days:
            let start = calendar.date(byAdding: .day, value: -7, to: now) ?? now.addingTimeInterval(-604_800)
            return start ... now
        case .custom:
            let start = min(customStartDate, customEndDate)
            let end = max(customStartDate, customEndDate)
            return start ... end
        }
    }

    private var filteredEvents: [CameraEvent] {
        let range = activeDateRange
        return container.events
            .filter { event in
                if pinnedOnly && !event.isPinned {
                    return false
                }
                if !selectedKinds.isEmpty && !selectedKinds.contains(event.kind) {
                    return false
                }
                if !selectedSources.isEmpty && !selectedSources.contains(event.source) {
                    return false
                }
                if let selectedCameraID, event.cameraID != selectedCameraID {
                    return false
                }
                if let range, !range.contains(event.timestamp) {
                    return false
                }
                return true
            }
            .sorted { $0.timestamp > $1.timestamp }
    }

    private var hasActiveFilters: Bool {
        pinnedOnly
            || !selectedKinds.isEmpty
            || !selectedSources.isEmpty
            || selectedCameraID != nil
            || datePreset != .all
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                filterHeader
                Divider()

                Group {
                    if filteredEvents.isEmpty {
                        emptyStateView
                    } else if displayMode == .list {
                        eventsListView
                    } else {
                        EventsTimelineView(
                            events: filteredEvents,
                            onSelectEvent: { selectedEventForPlayback = $0 },
                            onTogglePin: { togglePin(for: $0) },
                            onShareEvent: { prepareShare(for: $0) },
                            onDeleteEvent: { deleteEvent($0) }
                        )
                    }
                }
            }
            .navigationTitle("Events & Archive")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Picker("Display Mode", selection: $displayMode) {
                        ForEach(DisplayMode.allCases) { mode in
                            Label(
                                mode.rawValue,
                                systemImage: mode == .list ? "list.bullet" : "timeline.selection"
                            )
                            .tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("All Sources") {
                            selectedSources.removeAll()
                        }
                        Divider()
                        ForEach(EventSource.allCases, id: \.self) { source in
                            Button {
                                if selectedSources.contains(source) {
                                    selectedSources.remove(source)
                                } else {
                                    selectedSources.insert(source)
                                }
                            } label: {
                                Label(
                                    EventsPresentation.label(for: source),
                                    systemImage: selectedSources.contains(source) ? "checkmark.circle.fill" : EventsPresentation.iconName(for: source)
                                )
                            }
                        }
                        if hasActiveFilters {
                            Divider()
                            Button("Clear All Filters", role: .destructive) {
                                clearAllFilters()
                            }
                        }
                    } label: {
                        Label(
                            "Sources",
                            systemImage: selectedSources.isEmpty
                                ? "line.3.horizontal.decrease.circle"
                                : "line.3.horizontal.decrease.circle.fill"
                        )
                    }
                }
            }
            .sheet(item: $selectedEventForPlayback) { event in
                NavigationStack {
                    UnifiedReplayPlayerView(event: event, container: container)
                }
            }
            .sheet(item: $sharePayload) { payload in
                EventActivityViewController(items: payload.items)
                    .ignoresSafeArea()
            }
            .sheet(isPresented: $showingCustomDateSheet) {
                customDateRangeSheet
            }
            .alert("Events Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var filterHeader: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    // Pinned-only chip
                    Button {
                        pinnedOnly.toggle()
                    } label: {
                        Label("Pinned", systemImage: pinnedOnly ? "pin.fill" : "pin")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(pinnedOnly ? Color.orange.opacity(0.22) : Color.secondary.opacity(0.14))
                            .foregroundStyle(pinnedOnly ? Color.orange : Color.primary)
                            .clipShape(Capsule())
                            .overlay(
                                Capsule().stroke(pinnedOnly ? Color.orange : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)

                    // Camera picker chip
                    Menu {
                        Button("All Cameras") {
                            selectedCameraID = nil
                        }
                        Divider()
                        ForEach(container.cameras) { camera in
                            Button {
                                selectedCameraID = camera.id
                            } label: {
                                if selectedCameraID == camera.id {
                                    Label(camera.name, systemImage: "checkmark")
                                } else {
                                    Text(camera.name)
                                }
                            }
                        }
                    } label: {
                        let selectedName = container.cameras.first(where: { $0.id == selectedCameraID })?.name ?? "All Cameras"
                        Label(selectedName, systemImage: "video.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(selectedCameraID != nil ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.14))
                            .foregroundStyle(selectedCameraID != nil ? Color.accentColor : Color.primary)
                            .clipShape(Capsule())
                    }

                    // Date range picker chip
                    Menu {
                        ForEach(DateRangePreset.allCases) { preset in
                            Button {
                                if preset == .custom {
                                    datePreset = .custom
                                    showingCustomDateSheet = true
                                } else {
                                    datePreset = preset
                                }
                            } label: {
                                if datePreset == preset {
                                    Label(preset.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(preset.rawValue)
                                }
                            }
                        }
                    } label: {
                        Label(datePreset.rawValue, systemImage: "calendar")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(datePreset != .all ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.14))
                            .foregroundStyle(datePreset != .all ? Color.accentColor : Color.primary)
                            .clipShape(Capsule())
                    }

                    if hasActiveFilters {
                        Button("Reset") {
                            clearAllFilters()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 8)
                    }
                }
                .padding(.horizontal, 14)
            }

            // EventKind chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        selectedKinds.removeAll()
                    } label: {
                        Text("All Events")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(selectedKinds.isEmpty ? Color.accentColor : Color.secondary.opacity(0.14))
                            .foregroundStyle(selectedKinds.isEmpty ? Color.white : Color.primary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    ForEach(EventsPresentation.primaryFilterKinds, id: \.self) { kind in
                        let active = selectedKinds.contains(kind)
                        let tint = EventsPresentation.color(for: kind)
                        Button {
                            if active {
                                selectedKinds.remove(kind)
                            } else {
                                selectedKinds.insert(kind)
                            }
                        } label: {
                            Label(
                                EventsPresentation.label(for: kind),
                                systemImage: EventsPresentation.iconName(for: kind)
                            )
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(active ? tint.opacity(0.24) : Color.secondary.opacity(0.14))
                            .foregroundStyle(active ? tint : Color.primary)
                            .clipShape(Capsule())
                            .overlay(
                                Capsule().stroke(active ? tint : Color.clear, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }
        }
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var eventsListView: some View {
        List {
            ForEach(filteredEvents) { event in
                Button {
                    selectedEventForPlayback = event
                } label: {
                    EventRowView(event: event)
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        togglePin(for: event)
                    } label: {
                        Label(
                            event.isPinned ? "Unpin" : "Pin",
                            systemImage: event.isPinned ? "pin.slash.fill" : "pin.fill"
                        )
                    }
                    .tint(.orange)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        deleteEvent(event)
                    } label: {
                        Label("Delete", systemImage: "trash.fill")
                    }

                    Button {
                        prepareShare(for: event)
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .tint(.blue)
                }
                .contextMenu {
                    Button {
                        selectedEventForPlayback = event
                    } label: {
                        Label("Play Replay", systemImage: "play.circle.fill")
                    }

                    Button {
                        togglePin(for: event)
                    } label: {
                        Label(
                            event.isPinned ? "Unpin Clip" : "Pin Clip",
                            systemImage: event.isPinned ? "pin.slash" : "pin"
                        )
                    }

                    Button {
                        prepareShare(for: event)
                    } label: {
                        Label("Share Clip", systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button(role: .destructive) {
                        deleteEvent(event)
                    } label: {
                        Label("Delete Event", systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.plain)
        .refreshable {
            await container.reloadAll()
        }
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Events", systemImage: "film.stack")
        } description: {
            if hasActiveFilters {
                Text("No recorded or detected events match your active filters.")
            } else {
                Text("Motion, AI detections, ONVIF Profile G, SD card, and cloud events will appear here.")
            }
        } actions: {
            if hasActiveFilters {
                Button("Clear Filters") {
                    clearAllFilters()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var customDateRangeSheet: some View {
        NavigationStack {
            Form {
                Section("Filter Window") {
                    DatePicker("From", selection: $customStartDate, displayedComponents: [.date, .hourAndMinute])
                    DatePicker("To", selection: $customEndDate, displayedComponents: [.date, .hourAndMinute])
                }
            }
            .navigationTitle("Date Range")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showingCustomDateSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        datePreset = .custom
                        showingCustomDateSheet = false
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func clearAllFilters() {
        pinnedOnly = false
        selectedKinds.removeAll()
        selectedSources.removeAll()
        selectedCameraID = nil
        datePreset = .all
    }

    private func togglePin(for event: CameraEvent) {
        Task {
            do {
                try await container.pinEvent(id: event.id, pinned: !event.isPinned)
            } catch {
                errorMessage = "Unable to update pin state: \(error.localizedDescription)"
            }
        }
    }

    private func deleteEvent(_ event: CameraEvent) {
        Task {
            do {
                try await container.deleteEvent(id: event.id)
            } catch {
                errorMessage = "Unable to delete event: \(error.localizedDescription)"
            }
        }
    }

    private func prepareShare(for event: CameraEvent) {
        if let localURL = EventsPresentation.resolveLocalVideoURL(for: event) {
            sharePayload = EventSharePayload(items: [localURL])
            return
        }
        if let remote = event.remoteURI, let url = URL(string: remote), url.scheme != nil {
            sharePayload = EventSharePayload(items: [url])
            return
        }
        let summary = "\(event.cameraName) — \(EventsPresentation.label(for: event.kind)) (\(EventsPresentation.label(for: event.source))) at \(event.timestamp.formatted(date: .abbreviated, time: .shortened))"
        sharePayload = EventSharePayload(items: [summary])
    }
}

private struct EventRowView: View {
    let event: CameraEvent

    var body: some View {
        HStack(spacing: 12) {
            thumbnailView
                .frame(width: 84, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(event.cameraName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    if event.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    Spacer(minLength: 4)

                    Text(EventsPresentation.shortLabel(for: event.source))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(EventsPresentation.color(for: event.source).opacity(0.18))
                        .foregroundStyle(EventsPresentation.color(for: event.source))
                        .clipShape(Capsule())
                }

                HStack(spacing: 6) {
                    Label(
                        EventsPresentation.label(for: event.kind),
                        systemImage: EventsPresentation.iconName(for: event.kind)
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EventsPresentation.color(for: event.kind))

                    if let confidence = event.confidence {
                        Text("\(Int((confidence * 100.0).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if event.durationSeconds > 0 {
                        Text("• \(EventsPresentation.formattedDuration(event.durationSeconds))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Text(event.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var thumbnailView: some View {
        if let image = EventsPresentation.resolveThumbnailImage(for: event) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(EventsPresentation.color(for: event.kind).opacity(0.16))
                Image(systemName: EventsPresentation.iconName(for: event.kind))
                    .font(.title3)
                    .foregroundStyle(EventsPresentation.color(for: event.kind))
            }
        }
    }
}
