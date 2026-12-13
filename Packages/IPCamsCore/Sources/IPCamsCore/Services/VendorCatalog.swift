import Foundation

/// Errors thrown while loading or resolving camera vendor templates.
public enum VendorCatalogError: Error, Sendable, Equatable {
    case vendorNotFound(String)
    case modelNotFound(vendorID: String, modelID: String)
    case invalidBasedOnReference(String)
    case inheritanceCycle(chain: [String])
    case maxInheritanceDepthExceeded(Int)
}

/// Loads camera vendor definitions, resolves multi-level `basedOn` inheritance, and expands template placeholders.
public struct VendorCatalog: Sendable, Equatable {
    private struct CatalogWrapper: Codable {
        let vendors: [VendorDefinition]
    }

    private let vendorsByID: [String: VendorDefinition]
    private let orderedVendorIDs: [String]
    public let maxInheritanceDepth: Int

    public init(vendors: [VendorDefinition], maxInheritanceDepth: Int = 16) {
        var map: [String: VendorDefinition] = [:]
        var order: [String] = []
        for vendor in vendors {
            if map[vendor.id] == nil {
                order.append(vendor.id)
            }
            map[vendor.id] = vendor
        }
        self.vendorsByID = map
        self.orderedVendorIDs = order
        self.maxInheritanceDepth = max(1, maxInheritanceDepth)
    }

    /// Loads a `VendorCatalog` from JSON data (accepts either `[VendorDefinition]` or `{"vendors": [...]}`).
    public static func load(from data: Data) throws -> VendorCatalog {
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([VendorDefinition].self, from: data) {
            return VendorCatalog(vendors: array)
        }
        let wrapper = try decoder.decode(CatalogWrapper.self, from: data)
        return VendorCatalog(vendors: wrapper.vendors)
    }

    /// Loads a `VendorCatalog` from a JSON file URL.
    public static func load(from url: URL) throws -> VendorCatalog {
        let data = try Data(contentsOf: url)
        return try load(from: data)
    }

    public func allVendors() -> [VendorDefinition] {
        orderedVendorIDs.compactMap { vendorsByID[$0] }
    }

    public func vendor(id: String) -> VendorDefinition? {
        vendorsByID[id]
    }

    /// Resolves a model template including multi-level `basedOn` inheritance with cycle detection.
    public func resolveModel(vendorID: String, modelID: String) throws -> CameraModelTemplate {
        var visitedKeys: Set<String> = []
        var chain: [String] = []
        var templatesFromChildToRoot: [CameraModelTemplate] = []

        var currentVendorID = vendorID
        var currentModelID = modelID

        while true {
            let compositeKey = "\(currentVendorID):\(currentModelID)"
            if visitedKeys.contains(compositeKey) {
                chain.append(compositeKey)
                throw VendorCatalogError.inheritanceCycle(chain: chain)
            }
            if chain.count >= maxInheritanceDepth {
                throw VendorCatalogError.maxInheritanceDepthExceeded(maxInheritanceDepth)
            }

            visitedKeys.insert(compositeKey)
            chain.append(compositeKey)

            guard let vendor = vendorsByID[currentVendorID] else {
                throw VendorCatalogError.vendorNotFound(currentVendorID)
            }
            guard let model = vendor.models.first(where: { $0.id == currentModelID }) else {
                throw VendorCatalogError.modelNotFound(vendorID: currentVendorID, modelID: currentModelID)
            }

            templatesFromChildToRoot.append(model)

            guard let basedOn = model.basedOn?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !basedOn.isEmpty else {
                break
            }

            let parsed = try parseBasedOn(basedOn, defaultVendorID: currentVendorID)
            currentVendorID = parsed.vendorID
            currentModelID = parsed.modelID
        }

        // Fold from root ancestor down to the requested child template.
        var resolved = templatesFromChildToRoot[templatesFromChildToRoot.count - 1]
        for index in stride(from: templatesFromChildToRoot.count - 2, through: 0, by: -1) {
            resolved = resolved.merging(child: templatesFromChildToRoot[index])
        }
        return resolved
    }

    /// Resolves every model belonging to the given vendor.
    public func resolveAllModels(forVendor vendorID: String) throws -> [CameraModelTemplate] {
        guard let vendor = vendorsByID[vendorID] else {
            throw VendorCatalogError.vendorNotFound(vendorID)
        }
        return try vendor.models.map { try resolveModel(vendorID: vendorID, modelID: $0.id) }
    }

    /// Expands `%USERNAME%`, `%PASSWORD%`, `%PRESETNO%`, `%CHANNEL%`, `%VALUE%`, `%TOKEN%`, `%HOST%`, `%PORT%` and extra placeholders.
    public func expand(_ template: String, values: VendorPlaceholderValues) -> String {
        var result = template

        let encodedUsername = values.username.map {
            values.urlEncodeCredentials ? encodeURLComponent($0) : $0
        }
        let encodedPassword = values.password.map {
            values.urlEncodeCredentials ? encodeURLComponent($0) : $0
        }

        let standardReplacements: [(String, String?)] = [
            ("%USERNAME%", encodedUsername),
            ("%PASSWORD%", encodedPassword),
            ("%PRESETNO%", values.presetNumber.map(String.init)),
            ("%CHANNEL%", values.channel.map(String.init)),
            ("%VALUE%", values.value),
            ("%TOKEN%", values.token),
            ("%HOST%", values.host),
            ("%PORT%", values.port.map(String.init))
        ]

        for (placeholder, replacement) in standardReplacements {
            if let replacement {
                result = result.replacingOccurrences(of: placeholder, with: replacement)
            }
        }

        for (key, value) in values.extra {
            let token = key.hasPrefix("%") && key.hasSuffix("%") ? key : "%\(key)%"
            result = result.replacingOccurrences(of: token, with: value)
        }

        return result
    }

    /// Builds a `CameraConfig` from a resolved vendor model template.
    public func makeCameraConfig(
        vendorID: String,
        modelID: String,
        name: String,
        homeEndpoint: NetworkEndpoint,
        values: VendorPlaceholderValues = VendorPlaceholderValues()
    ) throws -> CameraConfig {
        let resolved = try resolveModel(vendorID: vendorID, modelID: modelID)
        var effectiveValues = values
        if effectiveValues.host == nil { effectiveValues.host = homeEndpoint.host }
        if effectiveValues.port == nil { effectiveValues.port = homeEndpoint.port }

        let mainPath = (resolved.rtsp ?? resolved.push ?? resolved.snap ?? "")
        let subPath = resolved.rtsp2 ?? resolved.push2 ?? resolved.snap2

        let expandedMain = mainPath.isEmpty ? "" : expand(mainPath, values: effectiveValues)
        let expandedSub = subPath.map { expand($0, values: effectiveValues) }
        let expandedSnap = resolved.snap.map { expand($0, values: effectiveValues) }

        return CameraConfig(
            name: name,
            vendorId: vendorID,
            modelId: modelID,
            protocolMode: resolved.defaultProtocol ?? .auto,
            homeEndpoint: homeEndpoint,
            mainStreamPath: expandedMain,
            subStreamPath: expandedSub,
            snapshotPath: expandedSnap,
            username: values.username,
            ptz: PTZSettings(supported: !resolved.ptzCommands.isEmpty)
        )
    }

    private func parseBasedOn(
        _ raw: String,
        defaultVendorID: String
    ) throws -> (vendorID: String, modelID: String) {
        if let colonIndex = raw.firstIndex(of: ":") {
            let v = String(raw[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let m = String(raw[raw.index(after: colonIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty, !m.isEmpty else {
                throw VendorCatalogError.invalidBasedOnReference(raw)
            }
            return (v, m)
        } else {
            return (defaultVendorID, raw)
        }
    }

    private func encodeURLComponent(_ raw: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "!*'();:@&=+$,/?%#[]")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }
}
