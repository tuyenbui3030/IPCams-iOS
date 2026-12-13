import AVFoundation
import Foundation
import IPCamsCore
import IPCamsNetwork

/// Resolved playback descriptor consumed by the unified Replay player UI.
public struct ReplayPlaybackConfiguration: Sendable, Equatable {
    public let url: URL
    public let headers: [String: String]
    public let durationSeconds: TimeInterval?
    public let startDate: Date?
    public let endDate: Date?
    public let isRTSPStream: Bool
    public let title: String?

    public init(
        url: URL,
        headers: [String: String] = [:],
        durationSeconds: TimeInterval? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil,
        isRTSPStream: Bool = false,
        title: String? = nil
    ) {
        self.url = url
        self.headers = headers
        self.durationSeconds = durationSeconds
        self.startDate = startDate
        self.endDate = endDate
        self.isRTSPStream = isRTSPStream
        self.title = title
    }
}

/// Unified replay source interface across local MP4 files, ONVIF Profile G RTSP replay,
/// and HLS/cloud HTTP streams for the single Replay UI player.
public protocol ReplaySourceAdapter: Sendable {
    func resolvePlaybackConfiguration() async throws -> ReplayPlaybackConfiguration
    func makePlayerItem() async throws -> AVPlayerItem
}

public extension ReplaySourceAdapter {
    func makePlayerItem() async throws -> AVPlayerItem {
        let config = try await resolvePlaybackConfiguration()
        let options: [String: Any] = config.headers.isEmpty
            ? [:]
            : ["AVURLAssetHTTPHeaderFieldsKey": config.headers]
        let asset = AVURLAsset(url: config.url, options: options.isEmpty ? nil : options)
        return AVPlayerItem(asset: asset)
    }
}

/// Replays a locally recorded `.mp4` or `.mov` file.
public struct LocalMP4ReplayAdapter: ReplaySourceAdapter, Sendable {
    public let fileURL: URL
    public let title: String?
    public let startDate: Date?
    public let endDate: Date?

    public init(
        fileURL: URL,
        title: String? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil
    ) {
        self.fileURL = fileURL
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
    }

    public func resolvePlaybackConfiguration() async throws -> ReplayPlaybackConfiguration {
        let asset = AVURLAsset(url: fileURL)
        let cmDuration = try? await asset.load(.duration)
        let loadedSeconds = cmDuration.flatMap { $0.isNumeric && $0.seconds.isFinite ? $0.seconds : nil }
        let explicitDuration: TimeInterval? = {
            if let startDate, let endDate {
                return max(0, endDate.timeIntervalSince(startDate))
            }
            return nil
        }()

        return ReplayPlaybackConfiguration(
            url: fileURL,
            headers: [:],
            durationSeconds: explicitDuration ?? loadedSeconds,
            startDate: startDate,
            endDate: endDate,
            isRTSPStream: false,
            title: title ?? fileURL.lastPathComponent
        )
    }
}

/// Resolves an ONVIF Profile G recording's RTSP replay URI via `ONVIFClient.getReplayUri`
/// and computes `(endDate - startDate)` duration for the seek bar.
public struct ONVIFProfileGReplayAdapter: ReplaySourceAdapter, Sendable {
    public let onvifClient: ONVIFClient
    public let recordingToken: String
    public let transport: ONVIFStreamTransport
    public let startDate: Date?
    public let endDate: Date?
    public let username: String?
    public let password: String?
    public let title: String?

    public init(
        onvifClient: ONVIFClient,
        recordingToken: String,
        transport: ONVIFStreamTransport = .rtspOverTCP,
        startDate: Date? = nil,
        endDate: Date? = nil,
        username: String? = nil,
        password: String? = nil,
        title: String? = nil
    ) {
        self.onvifClient = onvifClient
        self.recordingToken = recordingToken
        self.transport = transport
        self.startDate = startDate
        self.endDate = endDate
        self.username = username
        self.password = password
        self.title = title
    }

    public func resolvePlaybackConfiguration() async throws -> ReplayPlaybackConfiguration {
        let mediaURI = try await onvifClient.getReplayUri(
            recordingToken: recordingToken,
            transport: transport
        )
        let resolvedURL = Self.injectCredentialsIfNeeded(
            into: mediaURI.uri,
            username: username,
            password: password
        )
        let duration: TimeInterval?
        if let startDate, let endDate {
            duration = max(0, endDate.timeIntervalSince(startDate))
        } else {
            duration = nil
        }

        return ReplayPlaybackConfiguration(
            url: resolvedURL,
            headers: [:],
            durationSeconds: duration,
            startDate: startDate,
            endDate: endDate,
            isRTSPStream: resolvedURL.scheme?.lowercased().hasPrefix("rtsp") ?? true,
            title: title ?? recordingToken
        )
    }

    private static func injectCredentialsIfNeeded(
        into url: URL,
        username: String?,
        password: String?
    ) -> URL {
        guard let username, !username.isEmpty,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil else {
            return url
        }
        components.user = username
        components.password = password
        return components.url ?? url
    }
}

/// Replays `.m3u8` HLS, `.mpd`, or authenticated HTTP/Cloud video streams.
public struct HLSReplayAdapter: ReplaySourceAdapter, Sendable {
    public let streamURL: URL
    public let headers: [String: String]
    public let durationSeconds: TimeInterval?
    public let startDate: Date?
    public let endDate: Date?
    public let title: String?

    public init(
        streamURL: URL,
        headers: [String: String] = [:],
        durationSeconds: TimeInterval? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil,
        title: String? = nil
    ) {
        self.streamURL = streamURL
        self.headers = headers
        self.durationSeconds = durationSeconds
        self.startDate = startDate
        self.endDate = endDate
        self.title = title
    }

    public func resolvePlaybackConfiguration() async throws -> ReplayPlaybackConfiguration {
        let computedDuration: TimeInterval?
        if let durationSeconds {
            computedDuration = durationSeconds
        } else if let startDate, let endDate {
            computedDuration = max(0, endDate.timeIntervalSince(startDate))
        } else {
            computedDuration = nil
        }

        return ReplayPlaybackConfiguration(
            url: streamURL,
            headers: headers,
            durationSeconds: computedDuration,
            startDate: startDate,
            endDate: endDate,
            isRTSPStream: false,
            title: title
        )
    }
}
