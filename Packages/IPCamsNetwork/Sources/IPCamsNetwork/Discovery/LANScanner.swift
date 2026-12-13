import Foundation
import IPCamsCore
import Network

/// Errors produced by IPv4 range parsing or LAN scanning.
public enum LANScannerError: Error, Sendable, Equatable {
    case invalidIPAddress(String)
    case invalidCIDR(String)
    case invalidRange(start: String, end: String)
    case invalidPort(Int)
}

/// Inclusive IPv4 address range supporting dotted-quad bounds and CIDR notation.
public struct IPv4Range: Sendable, Equatable, Hashable {
    public let start: UInt32
    public let end: UInt32

    public init(start: UInt32, end: UInt32) throws {
        guard start <= end else {
            throw LANScannerError.invalidRange(
                start: Self.formatIPv4(start),
                end: Self.formatIPv4(end)
            )
        }
        self.start = start
        self.end = end
    }

    public init(startIP: String, endIP: String) throws {
        guard let startValue = Self.parseIPv4(startIP) else {
            throw LANScannerError.invalidIPAddress(startIP)
        }
        guard let endValue = Self.parseIPv4(endIP) else {
            throw LANScannerError.invalidIPAddress(endIP)
        }
        try self.init(start: startValue, end: endValue)
    }

    /// Parses CIDR notation (e.g., `"192.168.1.0/24"`).
    /// When `includeNetworkAndBroadcast` is `false` and prefix <= 30, excludes network and broadcast addresses.
    public init(cidr: String, includeNetworkAndBroadcast: Bool = false) throws {
        let parts = cidr.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/")
        guard parts.count == 2,
              let baseIP = Self.parseIPv4(String(parts[0])),
              let prefix = Int(parts[1]),
              (0 ... 32).contains(prefix) else {
            throw LANScannerError.invalidCIDR(cidr)
        }

        let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << (32 - prefix))
        let network = baseIP & mask
        let broadcast = network | ~mask

        if !includeNetworkAndBroadcast && prefix <= 30 {
            try self.init(start: network + 1, end: broadcast - 1)
        } else {
            try self.init(start: network, end: broadcast)
        }
    }

    public var count: Int {
        Int(end - start) + 1
    }

    public var startAddress: String { Self.formatIPv4(start) }
    public var endAddress: String { Self.formatIPv4(end) }

    public func addresses() -> [String] {
        (start ... end).map { Self.formatIPv4($0) }
    }

    public static func parseIPv4(_ string: String) -> UInt32? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let octets = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }

        var result: UInt32 = 0
        for part in octets {
            guard !part.isEmpty,
                  let byte = UInt8(part),
                  !(part.count > 1 && part.first == "0") else {
                return nil
            }
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    public static func formatIPv4(_ value: UInt32) -> String {
        let a = (value >> 24) & 0xFF
        let b = (value >> 16) & 0xFF
        let c = (value >> 8) & 0xFF
        let d = value & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }
}

/// Protocol classification inferred from port / banner inspection.
public enum PortProtocolHint: String, Sendable, Equatable, Codable {
    case http
    case https
    case rtsp
    case onvif
    case proprietary
    case telnet
    case unknown
}

/// Basic security advisories detected during LAN fingerprinting.
public enum SecurityAdvisory: Sendable, Equatable, Hashable {
    case defaultCredentialsAccepted(port: Int, username: String)
    case unencryptedBasicAuth(port: Int, service: String)
    case exposedTelnet(port: Int)
    case unencryptedHTTPService(port: Int)

    public var summary: String {
        switch self {
        case let .defaultCredentialsAccepted(port, username):
            return "Default credentials accepted on port \(port) (user: \(username))"
        case let .unencryptedBasicAuth(port, service):
            return "Unencrypted \(service) Basic Auth enabled on port \(port)"
        case let .exposedTelnet(port):
            return "Exposed Telnet service detected on port \(port)"
        case let .unencryptedHTTPService(port):
            return "Unencrypted HTTP service on port \(port)"
        }
    }
}

/// Fingerprinted open port metadata on a discovered host.
public struct DiscoveredPortService: Sendable, Equatable, Hashable {
    public let port: Int
    public let protocolHint: PortProtocolHint
    public let statusLine: String?
    public let serverHeader: String?
    public let authScheme: String?
    public let vendorHint: String?

    public init(
        port: Int,
        protocolHint: PortProtocolHint,
        statusLine: String? = nil,
        serverHeader: String? = nil,
        authScheme: String? = nil,
        vendorHint: String? = nil
    ) {
        self.port = port
        self.protocolHint = protocolHint
        self.statusLine = statusLine
        self.serverHeader = serverHeader
        self.authScheme = authScheme
        self.vendorHint = vendorHint
    }
}

/// Host discovered during a LAN scan along with open ports, fingerprints, and progress counters.
public struct DiscoveredHost: Sendable, Equatable, Identifiable {
    public var id: String { ipAddress }

    public let ipAddress: String
    public let openPorts: [Int]
    public let services: [DiscoveredPortService]
    public let advisories: [SecurityAdvisory]
    public let scannedCount: Int
    public let totalCount: Int

    public init(
        ipAddress: String,
        openPorts: [Int],
        services: [DiscoveredPortService] = [],
        advisories: [SecurityAdvisory] = [],
        scannedCount: Int = 0,
        totalCount: Int = 0
    ) {
        self.ipAddress = ipAddress
        self.openPorts = openPorts
        self.services = services
        self.advisories = advisories
        self.scannedCount = scannedCount
        self.totalCount = totalCount
    }
}

/// High-level scan progress event stream item.
public enum LANScanEvent: Sendable, Equatable {
    case hostDiscovered(DiscoveredHost)
    case progress(scanned: Int, total: Int)
    case completed(discoveredCount: Int)
}

/// Configuration for `LANScanner`.
public struct LANScanConfiguration: Sendable, Equatable {
    public static let defaultCameraPorts: [Int] = [80, 554, 8000, 8080, 8899, 8554, 443, 8800, 9000]

    public let range: IPv4Range
    public let ports: [Int]
    public let connectTimeout: TimeInterval
    public let bannerTimeout: TimeInterval
    public let maxConcurrency: Int
    public let enableFingerprinting: Bool
    public let checkExposedTelnet: Bool
    public let checkDefaultCredentials: Bool
    public let defaultCredentials: [CredentialPair]

    public struct CredentialPair: Sendable, Equatable {
        public let username: String
        public let password: String

        public init(username: String, password: String) {
            self.username = username
            self.password = password
        }
    }

    public init(
        range: IPv4Range,
        ports: [Int] = LANScanConfiguration.defaultCameraPorts,
        connectTimeout: TimeInterval = 0.75,
        bannerTimeout: TimeInterval = 1.2,
        maxConcurrency: Int = 48,
        enableFingerprinting: Bool = true,
        checkExposedTelnet: Bool = true,
        checkDefaultCredentials: Bool = false,
        defaultCredentials: [CredentialPair] = [
            CredentialPair(username: "admin", password: "admin"),
            CredentialPair(username: "admin", password: ""),
            CredentialPair(username: "admin", password: "12345")
        ]
    ) {
        self.range = range
        self.ports = ports.filter { (1 ... 65535).contains($0) }
        self.connectTimeout = max(0.1, connectTimeout)
        self.bannerTimeout = max(0.2, bannerTimeout)
        self.maxConcurrency = max(1, maxConcurrency)
        self.enableFingerprinting = enableFingerprinting
        self.checkExposedTelnet = checkExposedTelnet
        self.checkDefaultCredentials = checkDefaultCredentials
        self.defaultCredentials = defaultCredentials
    }
}

private final class ScanProbeGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private let continuation: CheckedContinuation<T, Never>

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func complete(with value: T) {
        lock.lock()
        let shouldResume = !finished
        finished = true
        lock.unlock()
        if shouldResume {
            continuation.resume(returning: value)
        }
    }
}

private actor ScanProgressCounter {
    private var count = 0
    let total: Int

    init(total: Int) {
        self.total = total
    }

    func increment() -> Int {
        count += 1
        return count
    }
}

/// Concurrent IPv4 LAN scanner using `Network.framework` (`NWConnection`) with bounded `TaskGroup` concurrency,
/// HTTP/RTSP banner fingerprinting, and basic security advisory detection.
public final class LANScanner: Sendable {
    public init() {}

    /// Scans the configured IPv4 range and emits discovered hosts as `AsyncStream<DiscoveredHost>`.
    public func scanHosts(configuration: LANScanConfiguration) -> AsyncStream<DiscoveredHost> {
        AsyncStream { continuation in
            let task = Task {
                for await event in self.scan(configuration: configuration) {
                    if case let .hostDiscovered(host) = event {
                        continuation.yield(host)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Scans the configured IPv4 range and emits discovery, progress, and completion events.
    public func scan(configuration: LANScanConfiguration) -> AsyncStream<LANScanEvent> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .utility) {
                let totalHosts = configuration.range.count
                let counter = ScanProgressCounter(total: totalHosts)
                var discoveredTotal = 0

                let start = configuration.range.start
                let end = configuration.range.end
                var nextIP = start

                await withTaskGroup(of: DiscoveredHost?.self) { group in
                    func enqueueNext() {
                        guard !Task.isCancelled, nextIP <= end else { return }
                        let ipString = IPv4Range.formatIPv4(nextIP)
                        nextIP &+= 1
                        group.addTask {
                            await Self.scanSingleHost(
                                ipAddress: ipString,
                                configuration: configuration,
                                counter: counter
                            )
                        }
                    }

                    let initialBatch = min(configuration.maxConcurrency, totalHosts)
                    for _ in 0 ..< initialBatch {
                        enqueueNext()
                    }

                    while let result = await group.next() {
                        if Task.isCancelled {
                            group.cancelAll()
                            break
                        }
                        if let host = result {
                            discoveredTotal += 1
                            continuation.yield(.hostDiscovered(host))
                            continuation.yield(.progress(scanned: host.scannedCount, total: totalHosts))
                        }
                        enqueueNext()
                    }
                }

                continuation.yield(.completed(discoveredCount: discoveredTotal))
                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Single Host Probe & Fingerprinting

    private static func scanSingleHost(
        ipAddress: String,
        configuration: LANScanConfiguration,
        counter: ScanProgressCounter
    ) async -> DiscoveredHost? {
        var openPorts: [Int] = []
        for port in configuration.ports {
            if Task.isCancelled { break }
            if await probeTCPPort(host: ipAddress, port: port, timeout: configuration.connectTimeout) {
                openPorts.append(port)
            }
        }

        let scanned = await counter.increment()
        guard !openPorts.isEmpty else {
            return nil
        }

        var services: [DiscoveredPortService] = []
        var advisories: [SecurityAdvisory] = []

        if configuration.enableFingerprinting {
            for port in openPorts {
                if Task.isCancelled { break }
                let fingerprint = await fingerprintPort(
                    host: ipAddress,
                    port: port,
                    configuration: configuration,
                    advisories: &advisories
                )
                services.append(fingerprint)
            }
        } else {
            services = openPorts.map { port in
                DiscoveredPortService(port: port, protocolHint: defaultHint(for: port))
            }
        }

        if configuration.checkExposedTelnet {
            if openPorts.contains(23) {
                advisories.append(.exposedTelnet(port: 23))
            } else if await probeTCPPort(host: ipAddress, port: 23, timeout: configuration.connectTimeout) {
                advisories.append(.exposedTelnet(port: 23))
                services.append(DiscoveredPortService(port: 23, protocolHint: .telnet))
            }
        }

        return DiscoveredHost(
            ipAddress: ipAddress,
            openPorts: openPorts,
            services: services,
            advisories: deduplicateAdvisories(advisories),
            scannedCount: scanned,
            totalCount: counter.total
        )
    }

    private static func fingerprintPort(
        host: String,
        port: Int,
        configuration: LANScanConfiguration,
        advisories: inout [SecurityAdvisory]
    ) async -> DiscoveredPortService {
        switch port {
        case 554, 8554:
            let request = "OPTIONS rtsp://\(host):\(port)/ RTSP/1.0\r\nCSeq: 1\r\nUser-Agent: IPCamsScanner/1.0\r\n\r\n"
            if let data = await exchangeBanner(host: host, port: port, useTLS: false, request: Data(request.utf8), timeout: configuration.bannerTimeout) {
                let service = parseRTSPFingerprint(from: data, port: port)
                if service.authScheme?.caseInsensitiveCompare("Basic") == .orderedSame {
                    advisories.append(.unencryptedBasicAuth(port: port, service: "RTSP"))
                }
                return service
            }
            return DiscoveredPortService(port: port, protocolHint: .rtsp)

        case 80, 8000, 8080, 8899, 443:
            let isTLS = (port == 443)
            let request = "HEAD / HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: close\r\nUser-Agent: IPCamsScanner/1.0\r\n\r\n"
            if let data = await exchangeBanner(host: host, port: port, useTLS: isTLS, request: Data(request.utf8), timeout: configuration.bannerTimeout) {
                let service = parseHTTPFingerprint(from: data, port: port, isTLS: isTLS)
                if !isTLS {
                    if service.authScheme?.caseInsensitiveCompare("Basic") == .orderedSame {
                        advisories.append(.unencryptedBasicAuth(port: port, service: "HTTP"))
                    }
                    if configuration.checkDefaultCredentials,
                       let authHeader = extractRawHeader(named: "WWW-Authenticate", from: data) {
                        if let matchedUser = await testDefaultCredentials(
                            host: host,
                            port: port,
                            wwwAuthenticate: authHeader,
                            credentials: configuration.defaultCredentials,
                            timeout: configuration.bannerTimeout
                        ) {
                            advisories.append(.defaultCredentialsAccepted(port: port, username: matchedUser))
                        }
                    }
                }
                return service
            }
            return DiscoveredPortService(port: port, protocolHint: isTLS ? .https : (port == 8899 ? .onvif : .http))

        case 8800, 9000:
            return DiscoveredPortService(port: port, protocolHint: .proprietary)

        case 23:
            return DiscoveredPortService(port: port, protocolHint: .telnet)

        default:
            return DiscoveredPortService(port: port, protocolHint: .unknown)
        }
    }

    private static func testDefaultCredentials(
        host: String,
        port: Int,
        wwwAuthenticate: String,
        credentials: [LANScanConfiguration.CredentialPair],
        timeout: TimeInterval
    ) async -> String? {
        for pair in credentials {
            let authHeader: String?
            if let challenge = try? HTTPDigestAuth.parseChallenge(wwwAuthenticate) {
                authHeader = HTTPDigestAuth.authorizationHeader(
                    challenge: challenge,
                    username: pair.username,
                    password: pair.password,
                    method: "GET",
                    uri: "/"
                )
            } else if wwwAuthenticate.lowercased().contains("basic") {
                authHeader = HTTPBasicAuth.authorizationHeader(username: pair.username, password: pair.password)
            } else {
                authHeader = nil
            }

            guard let authHeader else { continue }
            let req = "GET / HTTP/1.1\r\nHost: \(host):\(port)\r\nAuthorization: \(authHeader)\r\nConnection: close\r\n\r\n"
            if let resp = await exchangeBanner(host: host, port: port, useTLS: false, request: Data(req.utf8), timeout: timeout),
               let text = String(data: resp, encoding: .utf8),
               let firstLine = text.components(separatedBy: "\r\n").first,
               firstLine.contains(" 200 ") || firstLine.contains(" 204 ") {
                return pair.username
            }
        }
        return nil
    }

    // MARK: - Pure Banner Parsers (Testable without sockets)

    public static func parseHTTPFingerprint(from data: Data, port: Int, isTLS: Bool) -> DiscoveredPortService {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverHeader = extractHeaderValue("Server", from: lines)
        let wwwAuth = extractHeaderValue("WWW-Authenticate", from: lines)
        let authScheme = wwwAuth?.split(separator: " ").first.map(String.init)

        let combined = [statusLine, serverHeader, text].compactMap { $0 }.joined(separator: " ").lowercased()
        let vendorHint = inferVendorHint(from: combined)
        let protoHint: PortProtocolHint
        if isTLS {
            protoHint = .https
        } else if combined.contains("onvif") || port == 8899 {
            protoHint = .onvif
        } else {
            protoHint = .http
        }

        return DiscoveredPortService(
            port: port,
            protocolHint: protoHint,
            statusLine: statusLine,
            serverHeader: serverHeader,
            authScheme: authScheme,
            vendorHint: vendorHint
        )
    }

    public static func parseRTSPFingerprint(from data: Data, port: Int) -> DiscoveredPortService {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverHeader = extractHeaderValue("Server", from: lines)
        let wwwAuth = extractHeaderValue("WWW-Authenticate", from: lines)
        let authScheme = wwwAuth?.split(separator: " ").first.map(String.init)
        let vendorHint = inferVendorHint(from: [serverHeader, text].compactMap { $0 }.joined(separator: " ").lowercased())

        return DiscoveredPortService(
            port: port,
            protocolHint: .rtsp,
            statusLine: statusLine,
            serverHeader: serverHeader,
            authScheme: authScheme,
            vendorHint: vendorHint
        )
    }

    public static func defaultHint(for port: Int) -> PortProtocolHint {
        switch port {
        case 80, 8000, 8080: return .http
        case 443: return .https
        case 554, 8554: return .rtsp
        case 8899: return .onvif
        case 8800, 9000: return .proprietary
        case 23: return .telnet
        default: return .unknown
        }
    }

    // MARK: - NWConnection Primitives

    public static func probeTCPPort(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        guard let portValue = UInt16(exactly: port),
              let nwPort = NWEndpoint.Port(rawValue: portValue) else {
            return false
        }

        return await withCheckedContinuation { continuation in
            let gate = ScanProbeGate(continuation)
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let queue = DispatchQueue(label: "com.ipcams.network.scanner.probe", qos: .utility)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.cancel()
                    gate.complete(with: true)
                case .failed, .cancelled:
                    gate.complete(with: false)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                connection.cancel()
                gate.complete(with: false)
            }
        }
    }

    private static func exchangeBanner(
        host: String,
        port: Int,
        useTLS: Bool,
        request: Data,
        timeout: TimeInterval
    ) async -> Data? {
        guard let portValue = UInt16(exactly: port),
              let nwPort = NWEndpoint.Port(rawValue: portValue) else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            let gate = ScanProbeGate<Data?>(continuation)
            let params: NWParameters = useTLS ? .tls : .tcp
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
            let queue = DispatchQueue(label: "com.ipcams.network.scanner.banner", qos: .utility)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: request, completion: .contentProcessed { sendError in
                        if sendError != nil {
                            connection.cancel()
                            gate.complete(with: nil)
                            return
                        }
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                            connection.cancel()
                            gate.complete(with: data)
                        }
                    })
                case .failed, .cancelled:
                    gate.complete(with: nil)
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                connection.cancel()
                gate.complete(with: nil)
            }
        }
    }

    // MARK: - Helpers

    private static func extractHeaderValue(_ headerName: String, from lines: [String]) -> String? {
        let prefix = headerName.lowercased() + ":"
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if line.lowercased().hasPrefix(prefix) {
                return String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func extractRawHeader(named name: String, from data: Data) -> String? {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        return extractHeaderValue(name, from: lines)
    }

    private static func inferVendorHint(from lowercasedText: String) -> String? {
        let signatures: [(needle: String, vendor: String)] = [
            ("hikvision", "Hikvision"),
            ("app-webs", "Hikvision"),
            ("dahua", "Dahua"),
            ("reolink", "Reolink"),
            ("tp-link", "TP-Link / Tapo"),
            ("tapo", "TP-Link / Tapo"),
            ("amcrest", "Amcrest"),
            ("axis", "Axis"),
            ("foscam", "Foscam"),
            ("ubiquiti", "Ubiquiti"),
            ("unifi", "Ubiquiti"),
            ("synology", "Synology"),
            ("frigate", "Frigate"),
            ("go2rtc", "go2rtc"),
            ("live555", "Live555 RTSP")
        ]
        for entry in signatures where lowercasedText.contains(entry.needle) {
            return entry.vendor
        }
        return nil
    }

    private static func deduplicateAdvisories(_ advisories: [SecurityAdvisory]) -> [SecurityAdvisory] {
        var seen: Set<SecurityAdvisory> = []
        return advisories.filter { seen.insert($0).inserted }
    }
}
