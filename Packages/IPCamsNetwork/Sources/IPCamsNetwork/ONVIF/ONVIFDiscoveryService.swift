import Darwin
import Foundation

/// UDP Multicast WS-Discovery service (`239.255.255.250:3702`) for ONVIF `dn:NetworkVideoTransmitter` devices.
///
/// Uses a POSIX UDP socket with `SO_REUSEADDR`, `SO_REUSEPORT`, and `IP_MULTICAST_TTL` for reliable iOS discovery
/// without requiring `NWConnectionGroup` multicast entitlements for basic probe responses.
public final class ONVIFDiscoveryService: Sendable {
    public static let multicastAddress = "239.255.255.250"
    public static let multicastPort: UInt16 = 3702

    public init() {}

    /// Discovers ONVIF devices on the local network, yielding unique `ONVIFDiscoveredDevice` entries as replies arrive.
    public func discover(
        timeout: TimeInterval = 3.0,
        multicastTTL: Int = 4,
        probeRetries: Int = 2,
        retryInterval: TimeInterval = 0.25
    ) -> AsyncThrowingStream<ONVIFDiscoveredDevice, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .utility) {
                do {
                    try Self.performDiscovery(
                        timeout: timeout,
                        multicastTTL: multicastTTL,
                        probeRetries: probeRetries,
                        retryInterval: retryInterval,
                        onDevice: { device in
                            continuation.yield(device)
                        }
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Convenience helper collecting all discovered devices until the discovery window closes.
    public func discoverAll(timeout: TimeInterval = 3.0) async throws -> [ONVIFDiscoveredDevice] {
        var devices: [ONVIFDiscoveredDevice] = []
        for try await device in discover(timeout: timeout) {
            devices.append(device)
        }
        return devices
    }

    // MARK: - SOAP Probe Builder & XML Parser

    /// Builds a WS-Discovery SOAP 1.2 `Probe` envelope targeting `dn:NetworkVideoTransmitter`.
    public static func buildProbeSOAP(messageID: UUID = UUID()) -> Data {
        let uuidString = messageID.uuidString.lowercased()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <e:Envelope xmlns:e="http://www.w3.org/2003/05/soap-envelope"
                    xmlns:w="http://schemas.xmlsoap.org/ws/2004/08/addressing"
                    xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery"
                    xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
          <e:Header>
            <w:MessageID>uuid:\(uuidString)</w:MessageID>
            <w:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</w:To>
            <w:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</w:Action>
          </e:Header>
          <e:Body>
            <d:Probe>
              <d:Types>dn:NetworkVideoTransmitter</d:Types>
            </d:Probe>
          </e:Body>
        </e:Envelope>
        """
        return Data(xml.utf8)
    }

    /// Parses a WS-Discovery `ProbeMatches` (or `Hello`) XML response into `ONVIFDiscoveredDevice` models.
    public static func parseProbeMatches(xmlData: Data) throws -> [ONVIFDiscoveredDevice] {
        let parserDelegate = ProbeMatchesXMLDelegate()
        let parser = XMLParser(data: xmlData)
        parser.delegate = parserDelegate
        parser.shouldProcessNamespaces = false
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "Unknown WS-Discovery XML parse error"
            throw ONVIFError.xmlParseError(reason)
        }
        return parserDelegate.matches
    }

    // MARK: - POSIX UDP Multicast Execution

    private static func performDiscovery(
        timeout: TimeInterval,
        multicastTTL: Int,
        probeRetries: Int,
        retryInterval: TimeInterval,
        onDevice: (ONVIFDiscoveredDevice) -> Void
    ) throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw makeSocketError()
        }
        defer {
            Darwin.close(fd)
        }

        var reuseAddr: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))

        var reusePort: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reusePort, socklen_t(MemoryLayout<Int32>.size))

        var ttl = UInt8(clamping: max(1, min(255, multicastTTL)))
        _ = Darwin.setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var loop: UInt8 = 0
        _ = Darwin.setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw makeSocketError()
        }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = multicastPort.bigEndian
        _ = multicastAddress.withCString { cStr in
            Darwin.inet_pton(AF_INET, cStr, &destAddr.sin_addr)
        }

        let interfaces = activeIPv4InterfaceAddresses()
        let attempts = max(1, probeRetries)
        let deadline = Date().addingTimeInterval(max(0.2, timeout))
        var nextProbeAt = Date()
        var probesSent = 0
        var seenEndpointRefs: Set<String> = []
        var receiveBuffer = [UInt8](repeating: 0, count: 65536)

        while Date() < deadline {
            if Task.isCancelled {
                throw CancellationError()
            }

            let now = Date()
            if probesSent < attempts && now >= nextProbeAt {
                let probeData = buildProbeSOAP(messageID: UUID())
                sendProbe(probeData, on: fd, destination: &destAddr, interfaceAddresses: interfaces)
                probesSent += 1
                nextProbeAt = now.addingTimeInterval(max(0.05, retryInterval))
            }

            let remainingMs = Int32(max(10, min(200, deadline.timeIntervalSinceNow * 1000)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollStatus = Darwin.poll(&pfd, 1, remainingMs)

            if pollStatus > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                var senderAddr = sockaddr_storage()
                var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let bytesRead = withUnsafeMutablePointer(to: &senderAddr) { storagePtr in
                    storagePtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.recvfrom(fd, &receiveBuffer, receiveBuffer.count, 0, sockPtr, &senderLen)
                    }
                }
                if bytesRead > 0 {
                    let payload = Data(receiveBuffer[0 ..< bytesRead])
                    if let parsedDevices = try? parseProbeMatches(xmlData: payload) {
                        for device in parsedDevices {
                            let dedupKey = device.endpointReference.isEmpty
                                ? (device.primaryServiceURL?.absoluteString ?? UUID().uuidString)
                                : device.endpointReference
                            if seenEndpointRefs.insert(dedupKey).inserted {
                                onDevice(device)
                            }
                        }
                    }
                }
            } else if pollStatus < 0 && errno != EINTR {
                throw makeSocketError()
            }
        }
    }

    private static func sendProbe(
        _ data: Data,
        on fd: Int32,
        destination: inout sockaddr_in,
        interfaceAddresses: [in_addr]
    ) {
        if interfaceAddresses.isEmpty {
            _ = sendRaw(data, on: fd, destination: &destination)
            return
        }
        for var iface in interfaceAddresses {
            _ = Darwin.setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &iface, socklen_t(MemoryLayout<in_addr>.size))
            _ = sendRaw(data, on: fd, destination: &destination)
        }
    }

    @discardableResult
    private static func sendRaw(_ data: Data, on fd: Int32, destination: inout sockaddr_in) -> ssize_t {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return withUnsafePointer(to: &destination) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.sendto(fd, baseAddress, data.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func activeIPv4InterfaceAddresses() -> [in_addr] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { Darwin.freeifaddrs(firstAddr) }

        var results: [in_addr] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let supportsMulticast = (flags & IFF_MULTICAST) != 0

            if isUp && !isLoopback && supportsMulticast,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                results.append(sin.sin_addr)
            }
            cursor = current.pointee.ifa_next
        }
        return results
    }

    private static func makeSocketError() -> ONVIFError {
        let code = errno
        let msg = String(cString: Darwin.strerror(code))
        return .socketError(errno: code, message: msg)
    }
}

// MARK: - WS-Discovery XML Parser

private final class ProbeMatchesXMLDelegate: NSObject, XMLParserDelegate {
    var matches: [ONVIFDiscoveredDevice] = []

    private var elementStack: [String] = []
    private var textBuffer = ""

    private var insideMatch = false
    private var endpointReference = ""
    private var typesText = ""
    private var scopesText = ""
    private var xAddrsText = ""
    private var metadataVersionText = ""

    private static func localName(_ elementName: String) -> String {
        if let idx = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...])
        }
        return elementName
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = Self.localName(elementName)
        elementStack.append(local)
        textBuffer = ""

        if local == "ProbeMatch" || local == "Hello" {
            insideMatch = true
            endpointReference = ""
            typesText = ""
            scopesText = ""
            xAddrsText = ""
            metadataVersionText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = Self.localName(elementName)
        let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

        if insideMatch {
            switch local {
            case "Address":
                if elementStack.contains("EndpointReference") && endpointReference.isEmpty {
                    endpointReference = trimmed
                }
            case "Types":
                typesText = trimmed
            case "Scopes":
                scopesText = trimmed
            case "XAddrs":
                xAddrsText = trimmed
            case "MetadataVersion":
                metadataVersionText = trimmed
            case "ProbeMatch", "Hello":
                let xAddrs = xAddrsText
                    .split(whereSeparator: { $0.isWhitespace })
                    .compactMap { URL(string: String($0)) }
                let types = typesText
                    .split(whereSeparator: { $0.isWhitespace })
                    .map(String.init)
                let scopes = scopesText
                    .split(whereSeparator: { $0.isWhitespace })
                    .map(String.init)

                let extracted = Self.extractScopeMetadata(from: scopes)
                let device = ONVIFDiscoveredDevice(
                    endpointReference: endpointReference,
                    xAddrs: xAddrs,
                    types: types,
                    scopes: scopes,
                    metadataVersion: Int(metadataVersionText),
                    hardware: extracted.hardware,
                    name: extracted.name,
                    manufacturer: extracted.manufacturer,
                    location: extracted.location
                )
                matches.append(device)
                insideMatch = false
            default:
                break
            }
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        textBuffer = ""
    }

    private static func extractScopeMetadata(
        from scopes: [String]
    ) -> (hardware: String?, name: String?, manufacturer: String?, location: String?) {
        var hardware: String?
        var name: String?
        var manufacturer: String?
        var location: String?

        for scope in scopes {
            let lower = scope.lowercased()
            if let value = scopeSuffix(scope, lower: lower, prefix: "onvif://www.onvif.org/hardware/") {
                hardware = value
            } else if let value = scopeSuffix(scope, lower: lower, prefix: "onvif://www.onvif.org/name/") {
                name = value
            } else if let value = scopeSuffix(scope, lower: lower, prefix: "onvif://www.onvif.org/manufacturer/") {
                manufacturer = value
            } else if let value = scopeSuffix(scope, lower: lower, prefix: "onvif://www.onvif.org/mfr/") {
                manufacturer = manufacturer ?? value
            } else if let value = scopeSuffix(scope, lower: lower, prefix: "onvif://www.onvif.org/location/") {
                location = value
            }
        }

        return (hardware, name, manufacturer, location)
    }

    private static func scopeSuffix(_ original: String, lower: String, prefix: String) -> String? {
        guard lower.hasPrefix(prefix) else { return nil }
        let raw = String(original.dropFirst(prefix.count))
        return raw.removingPercentEncoding ?? raw
    }
}
