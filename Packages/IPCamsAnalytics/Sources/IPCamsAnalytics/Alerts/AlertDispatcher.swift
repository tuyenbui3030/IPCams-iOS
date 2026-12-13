import Foundation
import IPCamsCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif

/// Built-in catalog of 14 named alert tones for motion, AI, sound, and doorbell events.
public enum AlertSound: String, Codable, Sendable, CaseIterable, Hashable {
    case chime
    case dingDong
    case doorbell
    case siren
    case alarmBell
    case chirp
    case pulse
    case sonar
    case klaxon
    case gentleTone
    case babyMonitorChime
    case tripleBeep
    case radar
    case urgentAlert

    public var displayName: String {
        switch self {
        case .chime: return "Chime"
        case .dingDong: return "Ding Dong"
        case .doorbell: return "Doorbell"
        case .siren: return "Siren"
        case .alarmBell: return "Alarm Bell"
        case .chirp: return "Chirp"
        case .pulse: return "Pulse"
        case .sonar: return "Sonar"
        case .klaxon: return "Klaxon"
        case .gentleTone: return "Gentle Tone"
        case .babyMonitorChime: return "Baby Monitor Chime"
        case .tripleBeep: return "Triple Beep"
        case .radar: return "Radar"
        case .urgentAlert: return "Urgent Alert"
        }
    }

    public var soundFileName: String {
        "\(rawValue).caf"
    }

    #if canImport(UserNotifications)
    public var notificationSound: UNNotificationSound {
        UNNotificationSound(named: UNNotificationSoundName(rawValue: soundFileName))
    }
    #endif
}

/// Configuration for Telegram Bot API alert delivery.
public struct TelegramAlertConfiguration: Codable, Sendable, Equatable {
    public var botToken: String
    public var chatID: String
    public var apiBaseURL: URL
    public var disableNotification: Bool
    public var parseMode: String?

    public init(
        botToken: String,
        chatID: String,
        apiBaseURL: URL = URL(string: "https://api.telegram.org")!,
        disableNotification: Bool = false,
        parseMode: String? = "HTML"
    ) {
        self.botToken = botToken
        self.chatID = chatID
        self.apiBaseURL = apiBaseURL
        self.disableNotification = disableNotification
        self.parseMode = parseMode
    }
}

/// Configuration for HTTP(S) JSON webhook dispatch.
public struct WebhookAlertConfiguration: Codable, Sendable, Equatable {
    public var url: URL
    public var headers: [String: String]
    public var timeoutInterval: TimeInterval

    public init(
        url: URL,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval = 10.0
    ) {
        self.url = url
        self.headers = headers
        self.timeoutInterval = max(1.0, timeoutInterval)
    }
}

/// Overall configuration for `AlertDispatcher`.
public struct AlertDispatcherConfiguration: Codable, Sendable, Equatable {
    public var localNotificationsEnabled: Bool
    public var notificationCooldownSeconds: TimeInterval
    public var alertSound: AlertSound
    public var vibrate: Bool
    public var telegram: TelegramAlertConfiguration?
    public var webhook: WebhookAlertConfiguration?
    public var enabledEventKinds: Set<EventKind>

    public static let defaultEnabledKinds: Set<EventKind> = [
        .motion, .person, .pet, .vehicle, .face, .sound, .doorbell
    ]

    public init(
        localNotificationsEnabled: Bool = true,
        notificationCooldownSeconds: TimeInterval = 30.0,
        alertSound: AlertSound = .chime,
        vibrate: Bool = true,
        telegram: TelegramAlertConfiguration? = nil,
        webhook: WebhookAlertConfiguration? = nil,
        enabledEventKinds: Set<EventKind> = AlertDispatcherConfiguration.defaultEnabledKinds
    ) {
        self.localNotificationsEnabled = localNotificationsEnabled
        self.notificationCooldownSeconds = max(0.0, notificationCooldownSeconds)
        self.alertSound = alertSound
        self.vibrate = vibrate
        self.telegram = telegram
        self.webhook = webhook
        self.enabledEventKinds = enabledEventKinds
    }
}

/// JSON event payload dispatched to HTTP(S) webhooks.
public struct WebhookEventPayload: Codable, Sendable, Equatable {
    public let eventID: UUID
    public let cameraID: UUID
    public let cameraName: String
    public let eventKind: EventKind
    public let timestamp: Date
    public let confidence: Double?
    public let roi: NormalizedRect?
    public let source: EventSource

    public init(
        eventID: UUID,
        cameraID: UUID,
        cameraName: String,
        eventKind: EventKind,
        timestamp: Date,
        confidence: Double? = nil,
        roi: NormalizedRect? = nil,
        source: EventSource = .local
    ) {
        self.eventID = eventID
        self.cameraID = cameraID
        self.cameraName = cameraName
        self.eventKind = eventKind
        self.timestamp = timestamp
        self.confidence = confidence
        self.roi = roi
        self.source = source
    }

    public init(event: CameraEvent) {
        self.init(
            eventID: event.id,
            cameraID: event.cameraID,
            cameraName: event.cameraName,
            eventKind: event.kind,
            timestamp: event.timestamp,
            confidence: event.confidence,
            roi: event.roiNormalized,
            source: event.source
        )
    }
}

/// Multipart/form-data builder used for Telegram `sendPhoto` and `sendVideo` uploads.
public struct MultipartFormData: Sendable {
    public let boundary: String
    private var bodyData: Data

    public init(boundary: String = "IPCamsBoundary-\(UUID().uuidString)") {
        self.boundary = boundary
        self.bodyData = Data()
    }

    public var contentTypeHeaderValue: String {
        "multipart/form-data; boundary=\(boundary)"
    }

    public mutating func addTextField(name: String, value: String) {
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        append("\(value)\r\n")
    }

    public mutating func addFileField(
        name: String,
        filename: String,
        mimeType: String,
        data: Data
    ) {
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
        append("Content-Type: \(mimeType)\r\n\r\n")
        bodyData.append(data)
        append("\r\n")
    }

    public mutating func finalize() -> Data {
        var finalData = bodyData
        finalData.append(Data("--\(boundary)--\r\n".utf8))
        return finalData
    }

    private mutating func append(_ string: String) {
        bodyData.append(Data(string.utf8))
    }
}

/// Errors produced during alert dispatch.
public enum AlertDispatcherError: Error, Sendable, Equatable {
    case invalidTelegramConfiguration
    case invalidURL(String)
    case httpFailure(statusCode: Int, body: String?)
    case telegramAPIError(description: String)
    case notificationError(String)
}

/// Outcome for an individual alert delivery channel.
public enum AlertChannelStatus: Sendable, Equatable {
    case delivered
    case skippedDisabled
    case skippedCooldown
    case skippedNotConfigured
    case failed(String)
}

/// Summary report returned after dispatching an event across all configured alert channels.
public struct AlertDispatchReport: Sendable, Equatable {
    public let eventID: UUID
    public let localNotification: AlertChannelStatus
    public let telegram: AlertChannelStatus
    public let webhook: AlertChannelStatus

    public init(
        eventID: UUID,
        localNotification: AlertChannelStatus,
        telegram: AlertChannelStatus,
        webhook: AlertChannelStatus
    ) {
        self.eventID = eventID
        self.localNotification = localNotification
        self.telegram = telegram
        self.webhook = webhook
    }
}

/// Payload passed to `LocalNotificationDelivering`.
public struct LocalNotificationPayload: Sendable, Equatable {
    public let identifier: String
    public let cameraID: UUID
    public let eventID: UUID
    public let eventKind: EventKind
    public let title: String
    public let body: String
    public let sound: AlertSound
    public let attachmentFileURL: URL?

    public init(
        identifier: String,
        cameraID: UUID,
        eventID: UUID,
        eventKind: EventKind,
        title: String,
        body: String,
        sound: AlertSound,
        attachmentFileURL: URL? = nil
    ) {
        self.identifier = identifier
        self.cameraID = cameraID
        self.eventID = eventID
        self.eventKind = eventKind
        self.title = title
        self.body = body
        self.sound = sound
        self.attachmentFileURL = attachmentFileURL
    }
}

/// Protocol abstracting `UNUserNotificationCenter` delivery for testability.
public protocol LocalNotificationDelivering: Sendable {
    func requestAuthorization() async throws -> Bool
    func deliver(_ payload: LocalNotificationPayload) async throws
}

/// Default `UNUserNotificationCenter` notification adapter on Apple platforms.
public struct UserNotificationCenterDeliverer: LocalNotificationDelivering, Sendable {
    public init() {}

    public func requestAuthorization() async throws -> Bool {
        #if canImport(UserNotifications) && (os(iOS) || os(macOS))
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        #else
        return false
        #endif
    }

    public func deliver(_ payload: LocalNotificationPayload) async throws {
        #if canImport(UserNotifications) && (os(iOS) || os(macOS))
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = payload.sound.notificationSound
        content.categoryIdentifier = "IPCAMS_ALERT_\(payload.eventKind.rawValue.uppercased())"
        content.threadIdentifier = payload.cameraID.uuidString
        content.userInfo = [
            "cameraID": payload.cameraID.uuidString,
            "eventID": payload.eventID.uuidString,
            "eventKind": payload.eventKind.rawValue
        ]

        if let attachmentURL = payload.attachmentFileURL,
           FileManager.default.fileExists(atPath: attachmentURL.path) {
            if let attachment = try? UNNotificationAttachment(
                identifier: "thumb-\(payload.eventID.uuidString)",
                url: attachmentURL,
                options: nil
            ) {
                content.attachments = [attachment]
            }
        }

        let request = UNNotificationRequest(
            identifier: payload.identifier,
            content: content,
            trigger: nil
        )
        try await UNUserNotificationCenter.current().add(request)
        #else
        throw AlertDispatcherError.notificationError("UserNotifications unavailable on this platform")
        #endif
    }
}

/// Protocol abstracting `URLSession` HTTP requests for deterministic testing.
public protocol AlertHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Default `URLSession`-backed HTTP transport.
public struct URLSessionAlertHTTPTransport: AlertHTTPTransport, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AlertDispatcherError.httpFailure(statusCode: -1, body: nil)
        }
        return (data, httpResponse)
    }
}

/// Coordinates reaction alerts (local `UNUserNotificationCenter`, Telegram Bot API, and HTTP(S) Webhooks)
/// when motion, AI, or audio events fire.
public actor AlertDispatcher {
    public private(set) var configuration: AlertDispatcherConfiguration

    private let notificationDeliverer: LocalNotificationDelivering
    private let httpTransport: AlertHTTPTransport
    private var lastNotificationByCamera: [UUID: Date] = [:]

    public init(
        configuration: AlertDispatcherConfiguration = AlertDispatcherConfiguration(),
        notificationDeliverer: LocalNotificationDelivering = UserNotificationCenterDeliverer(),
        httpTransport: AlertHTTPTransport = URLSessionAlertHTTPTransport()
    ) {
        self.configuration = configuration
        self.notificationDeliverer = notificationDeliverer
        self.httpTransport = httpTransport
    }

    public func updateConfiguration(_ newConfiguration: AlertDispatcherConfiguration) {
        configuration = newConfiguration
    }

    public func resetCooldowns(for cameraID: UUID? = nil) {
        if let cameraID {
            lastNotificationByCamera.removeValue(forKey: cameraID)
        } else {
            lastNotificationByCamera.removeAll()
        }
    }

    public func requestNotificationAuthorization() async throws -> Bool {
        try await notificationDeliverer.requestAuthorization()
    }

    /// Dispatches reactions for a `CameraEvent` across all enabled alert channels.
    @discardableResult
    public func dispatch(
        event: CameraEvent,
        snapshotData: Data? = nil,
        videoData: Data? = nil,
        now: Date = Date()
    ) async -> AlertDispatchReport {
        guard configuration.enabledEventKinds.contains(event.kind) else {
            return AlertDispatchReport(
                eventID: event.id,
                localNotification: .skippedDisabled,
                telegram: .skippedDisabled,
                webhook: .skippedDisabled
            )
        }

        let localStatus = await dispatchLocalNotification(event: event, now: now)
        let telegramStatus = await dispatchTelegram(event: event, snapshotData: snapshotData, videoData: videoData)
        let webhookStatus = await dispatchWebhook(event: event)

        return AlertDispatchReport(
            eventID: event.id,
            localNotification: localStatus,
            telegram: telegramStatus,
            webhook: webhookStatus
        )
    }

    // MARK: - Local Notifications

    private func dispatchLocalNotification(event: CameraEvent, now: Date) async -> AlertChannelStatus {
        guard configuration.localNotificationsEnabled else {
            return .skippedDisabled
        }

        if let lastDate = lastNotificationByCamera[event.cameraID],
           now.timeIntervalSince(lastDate) < configuration.notificationCooldownSeconds {
            return .skippedCooldown
        }

        let attachmentURL = event.thumbnailPath.map { URL(fileURLWithPath: $0) }
        let payload = LocalNotificationPayload(
            identifier: "ipcams-\(event.id.uuidString)",
            cameraID: event.cameraID,
            eventID: event.id,
            eventKind: event.kind,
            title: Self.notificationTitle(for: event),
            body: Self.notificationBody(for: event),
            sound: configuration.alertSound,
            attachmentFileURL: attachmentURL
        )

        do {
            try await notificationDeliverer.deliver(payload)
            lastNotificationByCamera[event.cameraID] = now
            return .delivered
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Telegram Bot API

    private func dispatchTelegram(
        event: CameraEvent,
        snapshotData: Data?,
        videoData: Data?
    ) async -> AlertChannelStatus {
        guard let telegramConfig = configuration.telegram else {
            return .skippedNotConfigured
        }

        let caption = Self.telegramCaption(for: event)
        do {
            let request: URLRequest
            if let videoData, !videoData.isEmpty {
                request = try Self.makeTelegramSendVideoRequest(
                    configuration: telegramConfig,
                    videoData: videoData,
                    filename: "clip-\(event.id.uuidString).mp4",
                    caption: caption
                )
            } else if let snapshotData, !snapshotData.isEmpty {
                request = try Self.makeTelegramSendPhotoRequest(
                    configuration: telegramConfig,
                    photoData: snapshotData,
                    filename: "snapshot-\(event.id.uuidString).jpg",
                    caption: caption
                )
            } else {
                request = try Self.makeTelegramSendMessageRequest(
                    configuration: telegramConfig,
                    text: caption
                )
            }

            let (data, response) = try await httpTransport.send(request)
            try Self.validateTelegramResponse(data: data, response: response)
            return .delivered
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Webhook

    private func dispatchWebhook(event: CameraEvent) async -> AlertChannelStatus {
        guard let webhookConfig = configuration.webhook else {
            return .skippedNotConfigured
        }

        do {
            let payload = WebhookEventPayload(event: event)
            let request = try Self.makeWebhookRequest(configuration: webhookConfig, payload: payload)
            let (data, response) = try await httpTransport.send(request)
            guard (200...299).contains(response.statusCode) else {
                let body = String(data: data, encoding: .utf8)
                throw AlertDispatcherError.httpFailure(statusCode: response.statusCode, body: body)
            }
            return .delivered
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Pure Request Builders & Formatters

    public static func encodeWebhookPayload(_ payload: WebhookEventPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(payload)
    }

    public static func makeWebhookRequest(
        configuration: WebhookAlertConfiguration,
        payload: WebhookEventPayload
    ) throws -> URLRequest {
        var request = URLRequest(url: configuration.url)
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.timeoutInterval
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in configuration.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = try encodeWebhookPayload(payload)
        return request
    }

    public static func makeTelegramSendMessageRequest(
        configuration: TelegramAlertConfiguration,
        text: String
    ) throws -> URLRequest {
        let url = try telegramEndpointURL(configuration: configuration, method: "sendMessage")
        var bodyDict: [String: Any] = [
            "chat_id": configuration.chatID,
            "text": text,
            "disable_notification": configuration.disableNotification
        ]
        if let parseMode = configuration.parseMode {
            bodyDict["parse_mode"] = parseMode
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyDict, options: [.sortedKeys])
        return request
    }

    public static func makeTelegramSendPhotoRequest(
        configuration: TelegramAlertConfiguration,
        photoData: Data,
        filename: String = "snapshot.jpg",
        caption: String? = nil,
        boundary: String = "IPCamsBoundary-\(UUID().uuidString)"
    ) throws -> URLRequest {
        let url = try telegramEndpointURL(configuration: configuration, method: "sendPhoto")
        var form = MultipartFormData(boundary: boundary)
        form.addTextField(name: "chat_id", value: configuration.chatID)
        if configuration.disableNotification {
            form.addTextField(name: "disable_notification", value: "true")
        }
        if let caption {
            form.addTextField(name: "caption", value: caption)
        }
        if let parseMode = configuration.parseMode {
            form.addTextField(name: "parse_mode", value: parseMode)
        }
        form.addFileField(
            name: "photo",
            filename: filename,
            mimeType: "image/jpeg",
            data: photoData
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(form.contentTypeHeaderValue, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finalize()
        return request
    }

    public static func makeTelegramSendVideoRequest(
        configuration: TelegramAlertConfiguration,
        videoData: Data,
        filename: String = "clip.mp4",
        caption: String? = nil,
        boundary: String = "IPCamsBoundary-\(UUID().uuidString)"
    ) throws -> URLRequest {
        let url = try telegramEndpointURL(configuration: configuration, method: "sendVideo")
        var form = MultipartFormData(boundary: boundary)
        form.addTextField(name: "chat_id", value: configuration.chatID)
        if configuration.disableNotification {
            form.addTextField(name: "disable_notification", value: "true")
        }
        if let caption {
            form.addTextField(name: "caption", value: caption)
        }
        if let parseMode = configuration.parseMode {
            form.addTextField(name: "parse_mode", value: parseMode)
        }
        form.addFileField(
            name: "video",
            filename: filename,
            mimeType: "video/mp4",
            data: videoData
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(form.contentTypeHeaderValue, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finalize()
        return request
    }

    private static func telegramEndpointURL(
        configuration: TelegramAlertConfiguration,
        method: String
    ) throws -> URL {
        let trimmedToken = configuration.botToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedChat = configuration.chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty, !trimmedChat.isEmpty else {
            throw AlertDispatcherError.invalidTelegramConfiguration
        }
        return configuration.apiBaseURL
            .appendingPathComponent("bot\(trimmedToken)")
            .appendingPathComponent(method)
    }

    private static func validateTelegramResponse(data: Data, response: HTTPURLResponse) throws {
        guard (200...299).contains(response.statusCode) else {
            throw AlertDispatcherError.httpFailure(
                statusCode: response.statusCode,
                body: String(data: data, encoding: .utf8)
            )
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ok = json["ok"] as? Bool,
           !ok {
            let description = (json["description"] as? String) ?? "Unknown Telegram API error"
            throw AlertDispatcherError.telegramAPIError(description: description)
        }
    }

    public static func notificationTitle(for event: CameraEvent) -> String {
        switch event.kind {
        case .motion: return "\(event.cameraName): Motion Detected"
        case .person: return "\(event.cameraName): Person Detected"
        case .pet: return "\(event.cameraName): Pet Detected"
        case .vehicle: return "\(event.cameraName): Vehicle Detected"
        case .face: return "\(event.cameraName): Face Detected"
        case .sound: return "\(event.cameraName): Sound Alert"
        case .doorbell: return "\(event.cameraName): Doorbell Ring"
        case .manualRecording: return "\(event.cameraName): Recording Started"
        case .system: return "\(event.cameraName): System Alert"
        }
    }

    public static func notificationBody(for event: CameraEvent) -> String {
        if let confidence = event.confidence {
            let pct = Int((confidence * 100.0).rounded())
            return "Detected \(event.kind.rawValue) (\(pct)% confidence)."
        }
        return "Detected \(event.kind.rawValue) event."
    }

    public static func telegramCaption(for event: CameraEvent) -> String {
        var parts: [String] = [
            "<b>\(event.cameraName)</b> — \(event.kind.rawValue.capitalized)"
        ]
        if let confidence = event.confidence {
            let pct = Int((confidence * 100.0).rounded())
            parts.append("Confidence: \(pct)%")
        }
        return parts.joined(separator: "\n")
    }
}
