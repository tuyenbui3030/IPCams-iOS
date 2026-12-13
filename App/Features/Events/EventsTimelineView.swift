import IPCamsCore
import SwiftUI
import UIKit

public struct EventsTimelineView: View {
    public let events: [CameraEvent]
    public let onSelectEvent: (CameraEvent) -> Void
    public let onTogglePin: (CameraEvent) -> Void
    public let onShareEvent: (CameraEvent) -> Void
    public let onDeleteEvent: (CameraEvent) -> Void

    @State private var selectedDay: Date
    @State private var scrubbedSecondsOfDay: Double = 12 * 3600
    @State private var focusedEventID: UUID?

    private static let totalSecondsInDay: Double = 86_400

    public init(
        events: [CameraEvent],
        onSelectEvent: @escaping (CameraEvent) -> Void,
        onTogglePin: @escaping (CameraEvent) -> Void,
        onShareEvent: @escaping (CameraEvent) -> Void,
        onDeleteEvent: @escaping (CameraEvent) -> Void
    ) {
        self.events = events
        self.onSelectEvent = onSelectEvent
        self.onTogglePin = onTogglePin
        self.onShareEvent = onShareEvent
        self.onDeleteEvent = onDeleteEvent

        let initialDay = Calendar.current.startOfDay(for: events.first?.timestamp ?? Date())
        _selectedDay = State(initialValue: initialDay)
        if let firstEvent = events.first {
            let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: firstEvent.timestamp)
            let hour: Int = comps.hour ?? 12
            let minute: Int = comps.minute ?? 0
            let second: Int = comps.second ?? 0
            let secs = Double(hour * 3600 + minute * 60 + second)
            _scrubbedSecondsOfDay = State(initialValue: secs)
            _focusedEventID = State(initialValue: firstEvent.id)
        }
    }

    private var dayEvents: [CameraEvent] {
        let calendar = Calendar.current
        return events
            .filter { calendar.isDate($0.timestamp, inSameDayAs: selectedDay) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    private var highlightedEvent: CameraEvent? {
        guard !dayEvents.isEmpty else { return nil }
        if let focusedEventID,
           let explicit = dayEvents.first(where: { $0.id == focusedEventID }) {
            return explicit
        }
        return nearestEvent(toSeconds: scrubbedSecondsOfDay)
    }

    public var body: some View {
        VStack(spacing: 12) {
            dayNavigatorBar
            scrubberCard
            legendBar

            if dayEvents.isEmpty {
                ContentUnavailableView {
                    Label("No Events on Selected Day", systemImage: "clock.badge.questionmark")
                } description: {
                    Text("Use the day arrows to inspect another 24-hour period.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(dayEvents) { event in
                            timelineRow(for: event)
                                .id(event.id)
                                .listRowBackground(
                                    highlightedEvent?.id == event.id
                                        ? EventsPresentation.color(for: event.kind).opacity(0.12)
                                        : Color.clear
                                )
                        }
                    }
                    .listStyle(.plain)
                    .onChange(of: focusedEventID) { _, newID in
                        guard let newID else { return }
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var dayNavigatorBar: some View {
        HStack {
            Button {
                shiftDay(by: -1)
            } label: {
                Image(systemName: "chevron.left.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)

            Spacer()

            VStack(spacing: 2) {
                Text(dayLabel(for: selectedDay))
                    .font(.headline)
                Text("\(dayEvents.count) event\(dayEvents.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                shiftDay(by: 1)
            } label: {
                Image(systemName: "chevron.right.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .disabled(Calendar.current.isDateInToday(selectedDay))
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private var scrubberCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("24-Hour Timeline", systemImage: "clock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Text(formattedTimeOfDay(scrubbedSecondsOfDay))
                    .font(.caption.monospacedDigit().weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.18))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(Capsule())
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let scrubberX = CGFloat(min(max(scrubbedSecondsOfDay / Self.totalSecondsInDay, 0), 1)) * width

                ZStack(alignment: .leading) {
                    // Track background
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                        .frame(height: 54)

                    // Hour tick marks
                    ForEach([0, 4, 8, 12, 16, 20, 24], id: \.self) { hour in
                        let fraction = CGFloat(hour) / 24.0
                        let xPos = fraction * width
                        VStack(spacing: 2) {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.35))
                                .frame(width: 1, height: 10)
                            Text(String(format: "%02d", hour))
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .position(x: min(max(xPos, 10), width - 10), y: 40)
                    }

                    // Event markers colored by EventKind (plus orange ring for pinned)
                    ForEach(dayEvents) { event in
                        let frac = CGFloat(secondsOfDay(for: event.timestamp) / Self.totalSecondsInDay)
                        let markerX = min(max(frac * width, 6), width - 6)
                        let markerColor = EventsPresentation.color(for: event.kind)
                        let isFocused = highlightedEvent?.id == event.id

                        RoundedRectangle(cornerRadius: 2)
                            .fill(markerColor)
                            .frame(width: isFocused ? 6 : 4, height: event.isPinned ? 24 : 18)
                            .overlay {
                                if event.isPinned {
                                    RoundedRectangle(cornerRadius: 2)
                                        .stroke(Color.orange, lineWidth: 1.5)
                                }
                            }
                            .position(x: markerX, y: 17)
                            .onTapGesture {
                                scrubbedSecondsOfDay = secondsOfDay(for: event.timestamp)
                                focusedEventID = event.id
                            }
                    }

                    // Active scrubber needle
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 2, height: 54)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .position(x: min(max(scrubberX, 1), width - 1), y: 27)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let ratio = min(max(value.location.x / width, 0), 1)
                            let seconds = Double(ratio) * Self.totalSecondsInDay
                            scrubbedSecondsOfDay = seconds
                            focusedEventID = nearestEvent(toSeconds: seconds)?.id
                        }
                )
            }
            .frame(height: 56)

            if let highlighted = highlightedEvent {
                Button {
                    onSelectEvent(highlighted)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: EventsPresentation.iconName(for: highlighted.kind))
                            .foregroundStyle(EventsPresentation.color(for: highlighted.kind))
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(highlighted.cameraName)
                                    .font(.caption.weight(.semibold))
                                if highlighted.isPinned {
                                    Image(systemName: "pin.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text("\(EventsPresentation.label(for: highlighted.kind)) • \(highlighted.timestamp.formatted(date: .omitted, time: .standard))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Label("Play", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.accentColor)
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                    .padding(8)
                    .background(Color.secondary.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 14)
    }

    private var legendBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                let legendKinds: [EventKind] = [.motion, .person, .pet, .vehicle, .face, .sound, .doorbell]
                ForEach(legendKinds, id: \.self) { kind in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(EventsPresentation.color(for: kind))
                            .frame(width: 8, height: 8)
                        Text(EventsPresentation.label(for: kind))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.orange, lineWidth: 1.5)
                        .frame(width: 8, height: 10)
                    Text("Pinned")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func timelineRow(for event: CameraEvent) -> some View {
        Button {
            scrubbedSecondsOfDay = secondsOfDay(for: event.timestamp)
            focusedEventID = event.id
            onSelectEvent(event)
        } label: {
            HStack(spacing: 12) {
                Text(event.timestamp.formatted(date: .omitted, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .leading)

                Circle()
                    .fill(EventsPresentation.color(for: event.kind))
                    .frame(width: 10, height: 10)
                    .overlay {
                        if event.isPinned {
                            Circle()
                                .stroke(Color.orange, lineWidth: 2)
                                .frame(width: 14, height: 14)
                        }
                    }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(event.cameraName)
                            .font(.subheadline.weight(.semibold))
                        if event.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(EventsPresentation.label(for: event.kind))
                            .font(.caption)
                            .foregroundStyle(EventsPresentation.color(for: event.kind))
                        Text("• \(EventsPresentation.shortLabel(for: event.source))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if event.durationSeconds > 0 {
                            Text("• \(EventsPresentation.formattedDuration(event.durationSeconds))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                Image(systemName: "play.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                onTogglePin(event)
            } label: {
                Label(event.isPinned ? "Unpin" : "Pin", systemImage: event.isPinned ? "pin.slash" : "pin")
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onDeleteEvent(event)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                onShareEvent(event)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .tint(.blue)
        }
    }

    private func shiftDay(by offset: Int) {
        if let next = Calendar.current.date(byAdding: .day, value: offset, to: selectedDay) {
            selectedDay = Calendar.current.startOfDay(for: next)
            focusedEventID = nil
        }
    }

    private func dayLabel(for date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return "Today"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Yesterday"
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func secondsOfDay(for date: Date) -> Double {
        let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let hour: Int = comps.hour ?? 0
        let minute: Int = comps.minute ?? 0
        let second: Int = comps.second ?? 0
        return Double(hour * 3600 + minute * 60 + second)
    }

    private func formattedTimeOfDay(_ seconds: Double) -> String {
        let clamped = max(0, min(Int(seconds.rounded()), 86_399))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    private func nearestEvent(toSeconds target: Double) -> CameraEvent? {
        dayEvents.min { lhs, rhs in
            abs(secondsOfDay(for: lhs.timestamp) - target) < abs(secondsOfDay(for: rhs.timestamp) - target)
        }
    }
}
