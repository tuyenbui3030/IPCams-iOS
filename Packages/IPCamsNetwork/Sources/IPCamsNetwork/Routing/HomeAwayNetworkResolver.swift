import Foundation
import IPCamsCore
import Network

/// Indicates whether the camera should be reached via its LAN `homeEndpoint` or WAN `remoteEndpoint`.
public enum NetworkRouteKind: String, Sendable, Equatable, Codable {
    case home
    case remote
}

/// Snapshot of the device's current network path observed via `NWPathMonitor`.
public struct NetworkPathState: Sendable, Equatable {
    public let isSatisfied: Bool
    public let isWiFi: Bool
    public let isWiredEthernet: Bool
    public let isCellular: Bool
    public let isExpensive: Bool
    public let isConstrained: Bool
    public let currentSSID: String?

    public init(
        isSatisfied: Bool,
        isWiFi: Bool,
        isWiredEthernet: Bool = false,
        isCellular: Bool,
        isExpensive: Bool = false,
        isConstrained: Bool = false,
        currentSSID: String? = nil
    ) {
        self.isSatisfied = isSatisfied
        self.isWiFi = isWiFi
        self.isWiredEthernet = isWiredEthernet
        self.isCellular = isCellular
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.currentSSID = currentSSID
    }

    public var isLocalInterface: Bool {
        isWiFi || isWiredEthernet
    }
}

/// Result of resolving a camera's active endpoint.
public struct ResolvedEndpoint: Sendable, Equatable {
    public let endpoint: NetworkEndpoint
    public let route: NetworkRouteKind
    public let reason: String

    public init(endpoint: NetworkEndpoint, route: NetworkRouteKind, reason: String) {
        self.endpoint = endpoint
        self.route = route
        self.reason = reason
    }
}

/// Optional TCP reachability probe for verifying whether a camera's `homeEndpoint` is reachable on the active LAN.
public typealias LANReachabilityProbe = @Sendable (NetworkEndpoint, TimeInterval) async -> Bool

/// Optional provider returning the active Wi-Fi SSID (e.g., bridged from `NEHotspotNetwork.fetchCurrent` in the App target).
public typealias WiFiSSIDProvider = @Sendable () async -> String?

private final class ProbeContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let continuation: CheckedContinuation<Bool, Never>

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func finish(_ value: Bool) {
        lock.lock()
        let shouldResume = !completed
        completed = true
        lock.unlock()
        if shouldResume {
            continuation.resume(returning: value)
        }
    }
}

private final class PathMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    let queue = DispatchQueue(label: "com.ipcams.network.path-monitor", qos: .utility)

    func start(handler: @escaping @Sendable (NWPath) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        monitor?.cancel()
        let fresh = NWPathMonitor()
        fresh.pathUpdateHandler = handler
        fresh.start(queue: queue)
        monitor = fresh
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        monitor?.cancel()
        monitor = nil
    }
}

/// Monitors device connectivity via `NWPathMonitor` and selects `camera.homeEndpoint` vs `camera.remoteEndpoint`.
public actor HomeAwayNetworkResolver {
    private let monitorBox: PathMonitorBox
    private let ssidProvider: WiFiSSIDProvider?
    private let reachabilityProbe: LANReachabilityProbe
    private let probeTimeout: TimeInterval

    private var currentState: NetworkPathState
    private var isMonitoring = false
    private var continuations: [UUID: AsyncStream<NetworkPathState>.Continuation] = [:]

    public init(
        ssidProvider: WiFiSSIDProvider? = nil,
        probeTimeout: TimeInterval = 1.2,
        reachabilityProbe: LANReachabilityProbe? = nil
    ) {
        self.monitorBox = PathMonitorBox()
        self.ssidProvider = ssidProvider
        self.probeTimeout = probeTimeout
        self.reachabilityProbe = reachabilityProbe ?? { endpoint, timeout in
            await Self.defaultTCPLanProbe(endpoint: endpoint, timeout: timeout)
        }
        self.currentState = NetworkPathState(
            isSatisfied: true,
            isWiFi: true,
            isWiredEthernet: false,
            isCellular: false
        )
    }

    deinit {
        monitorBox.stop()
    }

    /// Starts `NWPathMonitor` and begins emitting path updates.
    public func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        monitorBox.start { [weak self] path in
            guard let self else { return }
            Task {
                await self.handlePathUpdate(path)
            }
        }
    }

    /// Stops `NWPathMonitor` and finishes any active update streams.
    public func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false
        monitorBox.stop()
        for continuation in continuations.values {
            continuation.finish()
        }
        continuations.removeAll()
    }

    /// Returns the latest observed `NetworkPathState` (refreshing SSID if a provider is configured).
    public func snapshotState() async -> NetworkPathState {
        let ssid = await ssidProvider?()
        if ssid != currentState.currentSSID {
            currentState = NetworkPathState(
                isSatisfied: currentState.isSatisfied,
                isWiFi: currentState.isWiFi,
                isWiredEthernet: currentState.isWiredEthernet,
                isCellular: currentState.isCellular,
                isExpensive: currentState.isExpensive,
                isConstrained: currentState.isConstrained,
                currentSSID: ssid
            )
        }
        return currentState
    }

    /// Streams `NetworkPathState` changes as the device transitions between Wi-Fi, Ethernet, and Cellular.
    public func pathUpdates() -> AsyncStream<NetworkPathState> {
        startMonitoring()
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.yield(currentState)
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeContinuation(id)
                }
            }
        }
    }

    /// Resolves whether to connect to `camera.homeEndpoint` or `camera.remoteEndpoint`.
    public func resolveEndpoint(
        for camera: CameraConfig,
        probeLANIfNeeded: Bool = true
    ) async -> ResolvedEndpoint {
        let state = await snapshotState()
        return await resolveEndpoint(for: camera, pathState: state, probeLANIfNeeded: probeLANIfNeeded)
    }

    /// Pure/deterministic resolution entry point given an explicit `NetworkPathState`.
    public func resolveEndpoint(
        for camera: CameraConfig,
        pathState: NetworkPathState,
        probeLANIfNeeded: Bool = true
    ) async -> ResolvedEndpoint {
        guard let remoteEndpoint = camera.remoteEndpoint else {
            return ResolvedEndpoint(
                endpoint: camera.homeEndpoint,
                route: .home,
                reason: "no_remote_endpoint_configured"
            )
        }

        if pathState.isCellular && !pathState.isLocalInterface {
            return ResolvedEndpoint(
                endpoint: remoteEndpoint,
                route: .remote,
                reason: "cellular_interface"
            )
        }

        if !pathState.isSatisfied {
            return ResolvedEndpoint(
                endpoint: remoteEndpoint,
                route: .remote,
                reason: "network_unsatisfied"
            )
        }

        if pathState.isLocalInterface {
            let configuredSSIDs = camera.homeWiFiSSIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            if !configuredSSIDs.isEmpty, let activeSSID = pathState.currentSSID {
                let matched = configuredSSIDs.contains {
                    $0.caseInsensitiveCompare(activeSSID) == .orderedSame
                }
                if matched {
                    return ResolvedEndpoint(
                        endpoint: camera.homeEndpoint,
                        route: .home,
                        reason: "matched_home_ssid"
                    )
                } else {
                    return ResolvedEndpoint(
                        endpoint: remoteEndpoint,
                        route: .remote,
                        reason: "non_home_ssid"
                    )
                }
            }

            if probeLANIfNeeded {
                let reachable = await reachabilityProbe(camera.homeEndpoint, probeTimeout)
                if reachable {
                    return ResolvedEndpoint(
                        endpoint: camera.homeEndpoint,
                        route: .home,
                        reason: "lan_probe_reachable"
                    )
                }
                return ResolvedEndpoint(
                    endpoint: remoteEndpoint,
                    route: .remote,
                    reason: "lan_probe_unreachable"
                )
            }

            return ResolvedEndpoint(
                endpoint: camera.homeEndpoint,
                route: .home,
                reason: "local_interface_default"
            )
        }

        return ResolvedEndpoint(
            endpoint: remoteEndpoint,
            route: .remote,
            reason: "fallback_remote"
        )
    }

    // MARK: - Private

    private func removeContinuation(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func handlePathUpdate(_ path: NWPath) async {
        let ssid = await ssidProvider?()
        let next = NetworkPathState(
            isSatisfied: path.status == .satisfied,
            isWiFi: path.usesInterfaceType(.wifi),
            isWiredEthernet: path.usesInterfaceType(.wiredEthernet),
            isCellular: path.usesInterfaceType(.cellular),
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            currentSSID: ssid
        )
        currentState = next
        for continuation in continuations.values {
            continuation.yield(next)
        }
    }

    /// Default `NWConnection` TCP reachability probe for `homeEndpoint.host:homeEndpoint.port`.
    public static func defaultTCPLanProbe(endpoint: NetworkEndpoint, timeout: TimeInterval) async -> Bool {
        guard let portValue = UInt16(exactly: endpoint.port),
              let nwPort = NWEndpoint.Port(rawValue: portValue) else {
            return false
        }

        return await withCheckedContinuation { continuation in
            let gate = ProbeContinuationGate(continuation)
            let connection = NWConnection(
                host: NWEndpoint.Host(endpoint.host),
                port: nwPort,
                using: .tcp
            )
            let queue = DispatchQueue(label: "com.ipcams.network.lan-probe", qos: .utility)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.cancel()
                    gate.finish(true)
                case .failed, .cancelled:
                    gate.finish(false)
                default:
                    break
                }
            }
            connection.start(queue: queue)

            let deadline = DispatchTime.now() + max(0.2, timeout)
            queue.asyncAfter(deadline: deadline) {
                connection.cancel()
                gate.finish(false)
            }
        }
    }
}
