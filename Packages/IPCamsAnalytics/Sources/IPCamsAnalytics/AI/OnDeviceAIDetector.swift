import Foundation
import IPCamsCore
import IPCamsMedia
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(CoreML)
import CoreML
#endif

/// Platform-neutral representation of `ProcessInfo.ThermalState`.
public enum ThermalPressureLevel: String, Codable, Sendable, Equatable, Hashable {
    case nominal
    case fair
    case serious
    case critical

    #if os(iOS) || os(macOS) || os(tvOS) || os(watchOS)
    public init(thermalState: ProcessInfo.ThermalState) {
        switch thermalState {
        case .nominal:
            self = .nominal
        case .fair:
            self = .fair
        case .serious:
            self = .serious
        case .critical:
            self = .critical
        @unknown default:
            self = .serious
        }
    }
    #endif
}

/// Provider for current thermal pressure state (abstracted for deterministic testing).
public protocol ThermalStateProviding: Sendable {
    func currentThermalPressure() -> ThermalPressureLevel
}

/// Default provider backed by `ProcessInfo.processInfo.thermalState`.
public struct ProcessInfoThermalStateProvider: ThermalStateProviding, Sendable {
    public init() {}

    public func currentThermalPressure() -> ThermalPressureLevel {
        #if os(iOS) || os(macOS) || os(tvOS) || os(watchOS)
        return ThermalPressureLevel(thermalState: ProcessInfo.processInfo.thermalState)
        #else
        return .nominal
        #endif
    }
}

/// Minimum inference intervals enforced per thermal pressure level.
public struct AIThermalThrottlingPolicy: Codable, Sendable, Equatable {
    public var nominalInterval: TimeInterval
    public var fairInterval: TimeInterval
    public var seriousInterval: TimeInterval
    public var criticalInterval: TimeInterval

    public static let `default` = AIThermalThrottlingPolicy()

    public init(
        nominalInterval: TimeInterval = 0.2,
        fairInterval: TimeInterval = 0.5,
        seriousInterval: TimeInterval = 1.5,
        criticalInterval: TimeInterval = 4.0
    ) {
        self.nominalInterval = max(0, nominalInterval)
        self.fairInterval = max(0, fairInterval)
        self.seriousInterval = max(0, seriousInterval)
        self.criticalInterval = max(0, criticalInterval)
    }

    public func minimumInterval(for level: ThermalPressureLevel) -> TimeInterval {
        switch level {
        case .nominal:
            return nominalInterval
        case .fair:
            return fairInterval
        case .serious:
            return seriousInterval
        case .critical:
            return criticalInterval
        }
    }
}

/// Result emitted by `OnDeviceAIDetector`.
public struct AIDetectionResult: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let cameraID: UUID
    public let kind: EventKind
    public let confidence: Double
    public let boundingBox: IPCamsCore.NormalizedRect
    public let label: String
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        cameraID: UUID,
        kind: EventKind,
        confidence: Double,
        boundingBox: IPCamsCore.NormalizedRect,
        label: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.cameraID = cameraID
        self.kind = kind
        self.confidence = min(max(confidence, 0.0), 1.0)
        self.boundingBox = boundingBox.clamped
        self.label = label
        self.timestamp = timestamp
    }

    /// Converts this detection into a persistable `CameraEvent`.
    public func toCameraEvent(cameraName: String) -> CameraEvent {
        CameraEvent(
            cameraID: cameraID,
            cameraName: cameraName,
            kind: kind,
            source: .local,
            timestamp: timestamp,
            confidence: confidence,
            roiNormalized: boundingBox
        )
    }
}

/// Configuration for plugging in a custom CoreML model (e.g., YOLOv8 / Vehicle classifier) via `VNCoreMLRequest`.
public struct CustomCoreMLDetectorModel: @unchecked Sendable {
    public static let defaultVehicleLabels: Set<String> = [
        "car", "vehicle", "truck", "bus", "van", "suv", "motorcycle", "motorbike", "bicycle", "bike", "scooter"
    ]

    public let name: String
    public let labelMapping: [String: EventKind]
    public let defaultEventKind: EventKind

    #if canImport(Vision) && canImport(CoreML)
    public let visionModel: VNCoreMLModel

    public init(
        name: String = "CustomCoreML",
        visionModel: VNCoreMLModel,
        labelMapping: [String: EventKind] = CustomCoreMLDetectorModel.builtInLabelMapping(),
        defaultEventKind: EventKind = .vehicle
    ) {
        self.name = name
        self.visionModel = visionModel
        self.labelMapping = labelMapping
        self.defaultEventKind = defaultEventKind
    }

    public init(
        name: String = "CustomCoreML",
        mlModel: MLModel,
        labelMapping: [String: EventKind] = CustomCoreMLDetectorModel.builtInLabelMapping(),
        defaultEventKind: EventKind = .vehicle
    ) throws {
        let vnModel = try VNCoreMLModel(for: mlModel)
        self.init(
            name: name,
            visionModel: vnModel,
            labelMapping: labelMapping,
            defaultEventKind: defaultEventKind
        )
    }

    public init(
        name: String = "CustomCoreML",
        compiledModelURL: URL,
        configuration: MLModelConfiguration = MLModelConfiguration(),
        labelMapping: [String: EventKind] = CustomCoreMLDetectorModel.builtInLabelMapping(),
        defaultEventKind: EventKind = .vehicle
    ) throws {
        let mlModel = try MLModel(contentsOf: compiledModelURL, configuration: configuration)
        try self.init(
            name: name,
            mlModel: mlModel,
            labelMapping: labelMapping,
            defaultEventKind: defaultEventKind
        )
    }
    #endif

    public static func builtInLabelMapping() -> [String: EventKind] {
        var mapping: [String: EventKind] = [
            "person": .person,
            "human": .person,
            "pedestrian": .person,
            "face": .face,
            "pet": .pet,
            "animal": .pet,
            "dog": .pet,
            "cat": .pet,
            "bird": .pet
        ]
        for vehicle in defaultVehicleLabels {
            mapping[vehicle] = .vehicle
        }
        return mapping
    }

    public func eventKind(forLabel label: String) -> EventKind? {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let direct = labelMapping[normalized] {
            return direct
        }
        for (key, kind) in labelMapping where normalized.contains(key) {
            return kind
        }
        return defaultEventKind
    }
}

/// Errors thrown by `OnDeviceAIDetector`.
public enum OnDeviceAIDetectorError: Error, Sendable, Equatable {
    case visionUnavailableOnPlatform
    case failedToCreatePixelBuffer
    case visionRequestFailed(String)
}

/// Abstraction over Vision/CoreML frame inference (enables deterministic unit tests).
public protocol AIInferenceBackend: Sendable {
    func detect(
        in frame: DecodedVideoFrame,
        settings: AISettings,
        regionOfInterest: IPCamsCore.NormalizedRect?,
        customModel: CustomCoreMLDetectorModel?,
        evaluationDate: Date
    ) async throws -> [AIDetectionResult]
}

/// Apple Vision + optional CoreML (`VNCoreMLRequest`) on-device inference backend.
public struct AppleVisionInferenceBackend: AIInferenceBackend, Sendable {
    public init() {}

    public func detect(
        in frame: DecodedVideoFrame,
        settings: AISettings,
        regionOfInterest: IPCamsCore.NormalizedRect?,
        customModel: CustomCoreMLDetectorModel?,
        evaluationDate: Date
    ) async throws -> [AIDetectionResult] {
        #if canImport(Vision) && canImport(CoreVideo)
        guard let pixelBuffer = resolvePixelBuffer(from: frame) else {
            return []
        }

        let visionROI = OnDeviceAIDetector.visionRegionOfInterest(from: regionOfInterest)
        var requests: [VNRequest] = []
        var collected: [AIDetectionResult] = []

        let personRequest: VNDetectHumanRectanglesRequest?
        if settings.detectPerson {
            let req = VNDetectHumanRectanglesRequest()
            if #available(iOS 15.0, macOS 12.0, *) {
                req.upperBodyOnly = false
            }
            req.regionOfInterest = visionROI
            personRequest = req
            requests.append(req)
        } else {
            personRequest = nil
        }

        let petRequest: VNRecognizeAnimalsRequest?
        if settings.detectPet {
            let req = VNRecognizeAnimalsRequest()
            req.regionOfInterest = visionROI
            petRequest = req
            requests.append(req)
        } else {
            petRequest = nil
        }

        let faceRequest: VNDetectFaceRectanglesRequest?
        if settings.detectFace {
            let req = VNDetectFaceRectanglesRequest()
            req.regionOfInterest = visionROI
            faceRequest = req
            requests.append(req)
        } else {
            faceRequest = nil
        }

        #if canImport(CoreML)
        let coreMLRequest: VNCoreMLRequest?
        if settings.detectVehicle, let customModel {
            let req = VNCoreMLRequest(model: customModel.visionModel)
            req.imageCropAndScaleOption = .scaleFill
            req.regionOfInterest = visionROI
            coreMLRequest = req
            requests.append(req)
        } else {
            coreMLRequest = nil
        }
        #endif

        guard !requests.isEmpty else {
            return []
        }

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform(requests)
        } catch {
            throw OnDeviceAIDetectorError.visionRequestFailed(error.localizedDescription)
        }

        if let personObservations = personRequest?.results {
            for observation in personObservations {
                let confidence = Double(observation.confidence)
                guard confidence >= settings.confidenceThreshold else { continue }
                collected.append(
                    AIDetectionResult(
                        cameraID: frame.cameraID,
                        kind: .person,
                        confidence: confidence,
                        boundingBox: OnDeviceAIDetector.normalizedRect(fromVisionBox: observation.boundingBox),
                        label: "Person",
                        timestamp: evaluationDate
                    )
                )
            }
        }

        if let petObservations = petRequest?.results {
            for observation in petObservations {
                let topLabel = observation.labels.first
                let confidence = Double(topLabel?.confidence ?? observation.confidence)
                guard confidence >= settings.confidenceThreshold else { continue }
                let labelName = topLabel?.identifier ?? "Pet"
                collected.append(
                    AIDetectionResult(
                        cameraID: frame.cameraID,
                        kind: .pet,
                        confidence: confidence,
                        boundingBox: OnDeviceAIDetector.normalizedRect(fromVisionBox: observation.boundingBox),
                        label: labelName,
                        timestamp: evaluationDate
                    )
                )
            }
        }

        if let faceObservations = faceRequest?.results {
            for observation in faceObservations {
                let confidence = Double(observation.confidence)
                guard confidence >= settings.confidenceThreshold else { continue }
                collected.append(
                    AIDetectionResult(
                        cameraID: frame.cameraID,
                        kind: .face,
                        confidence: confidence,
                        boundingBox: OnDeviceAIDetector.normalizedRect(fromVisionBox: observation.boundingBox),
                        label: "Face",
                        timestamp: evaluationDate
                    )
                )
            }
        }

        #if canImport(CoreML)
        if let coreMLResults = coreMLRequest?.results, let customModel {
            for result in coreMLResults {
                if let objectObservation = result as? VNRecognizedObjectObservation {
                    guard let topLabel = objectObservation.labels.first else { continue }
                    let confidence = Double(topLabel.confidence)
                    guard confidence >= settings.confidenceThreshold else { continue }
                    let kind = customModel.eventKind(forLabel: topLabel.identifier) ?? .vehicle
                    guard Self.isKindEnabled(kind, in: settings) else { continue }
                    collected.append(
                        AIDetectionResult(
                            cameraID: frame.cameraID,
                            kind: kind,
                            confidence: confidence,
                            boundingBox: OnDeviceAIDetector.normalizedRect(fromVisionBox: objectObservation.boundingBox),
                            label: topLabel.identifier,
                            timestamp: evaluationDate
                        )
                    )
                } else if let classification = result as? VNClassificationObservation {
                    let confidence = Double(classification.confidence)
                    guard confidence >= settings.confidenceThreshold else { continue }
                    let kind = customModel.eventKind(forLabel: classification.identifier) ?? .vehicle
                    guard Self.isKindEnabled(kind, in: settings) else { continue }
                    collected.append(
                        AIDetectionResult(
                            cameraID: frame.cameraID,
                            kind: kind,
                            confidence: confidence,
                            boundingBox: regionOfInterest ?? .unit,
                            label: classification.identifier,
                            timestamp: evaluationDate
                        )
                    )
                }
            }
        }
        #endif

        return collected
        #else
        throw OnDeviceAIDetectorError.visionUnavailableOnPlatform
        #endif
    }

    #if canImport(CoreVideo)
    private func resolvePixelBuffer(from frame: DecodedVideoFrame) -> CVPixelBuffer? {
        if let existing = frame.pixelBuffer {
            return existing
        }
        guard let lumaPlane = frame.lumaPlane, frame.width > 0, frame.height > 0 else {
            return nil
        }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            frame.width,
            frame.height,
            kCVPixelFormatType_OneComponent8,
            nil,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(buffer) else {
            return nil
        }

        let dstStride = CVPixelBufferGetBytesPerRow(buffer)
        let srcStride = frame.lumaStride > 0 ? frame.lumaStride : frame.width
        lumaPlane.withUnsafeBytes { rawSrc in
            guard let srcPtr = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return }
            let dstPtr = dstBase.assumingMemoryBound(to: UInt8.self)
            let copyWidth = min(frame.width, min(srcStride, dstStride))
            for row in 0..<frame.height {
                let srcOffset = row * srcStride
                if srcOffset + copyWidth <= lumaPlane.count {
                    dstPtr.advanced(by: row * dstStride)
                        .update(from: srcPtr.advanced(by: srcOffset), count: copyWidth)
                }
            }
        }
        return buffer
    }
    #endif

    private static func isKindEnabled(_ kind: EventKind, in settings: AISettings) -> Bool {
        switch kind {
        case .person:
            return settings.detectPerson
        case .pet:
            return settings.detectPet
        case .vehicle:
            return settings.detectVehicle
        case .face:
            return settings.detectFace
        default:
            return true
        }
    }
}

/// On-device Apple Vision + optional CoreML detector supporting Person, Pet, Face,
/// and custom CoreML (e.g., Vehicle / YOLOv8) models with ROI cropping, `runOnlyOnMotion` gating,
/// confidence filtering, and `ProcessInfo.thermalState` throttling.
public actor OnDeviceAIDetector {
    public private(set) var settings: AISettings
    public private(set) var thermalPolicy: AIThermalThrottlingPolicy
    public private(set) var customModel: CustomCoreMLDetectorModel?

    private let backend: AIInferenceBackend
    private let thermalProvider: ThermalStateProviding
    private var lastInferenceDates: [UUID: Date] = [:]

    public init(
        settings: AISettings = AISettings(),
        thermalPolicy: AIThermalThrottlingPolicy = .default,
        customModel: CustomCoreMLDetectorModel? = nil,
        backend: AIInferenceBackend = AppleVisionInferenceBackend(),
        thermalProvider: ThermalStateProviding = ProcessInfoThermalStateProvider()
    ) {
        self.settings = settings
        self.thermalPolicy = thermalPolicy
        self.customModel = customModel
        self.backend = backend
        self.thermalProvider = thermalProvider
    }

    public func updateSettings(_ newSettings: AISettings) {
        settings = newSettings
    }

    public func setCustomModel(_ model: CustomCoreMLDetectorModel?) {
        customModel = model
    }

    public func updateThermalPolicy(_ policy: AIThermalThrottlingPolicy) {
        thermalPolicy = policy
    }

    public func resetThrottling(for cameraID: UUID? = nil) {
        if let cameraID {
            lastInferenceDates.removeValue(forKey: cameraID)
        } else {
            lastInferenceDates.removeAll()
        }
    }

    /// Evaluates a video frame according to `AISettings`, optional motion ROI, and thermal throttling.
    ///
    /// - Parameters:
    ///   - frame: Decoded video frame to inspect.
    ///   - motionROI: Active motion ROI in top-left normalized coordinates `[0.0, 1.0]`.
    ///     When `settings.runOnlyOnMotion == true` and `motionROI == nil`, inference is skipped.
    ///   - overrideSettings: Optional per-call `AISettings` override.
    ///   - now: Optional evaluation timestamp override (defaults to `frame.receivedAt`).
    public func process(
        frame: DecodedVideoFrame,
        motionROI: IPCamsCore.NormalizedRect? = nil,
        overrideSettings: AISettings? = nil,
        now: Date? = nil
    ) async throws -> [AIDetectionResult] {
        let activeSettings = overrideSettings ?? settings
        guard activeSettings.enabled else {
            return []
        }

        if activeSettings.runOnlyOnMotion && motionROI == nil {
            return []
        }

        let evalDate = now ?? frame.receivedAt
        let thermalLevel = thermalProvider.currentThermalPressure()
        let minInterval = thermalPolicy.minimumInterval(for: thermalLevel)

        if let lastRun = lastInferenceDates[frame.cameraID],
           evalDate.timeIntervalSince(lastRun) < minInterval {
            return []
        }

        let effectiveROI: IPCamsCore.NormalizedRect?
        if let roi = motionROI, roi.clamped.area > 0 {
            effectiveROI = roi.clamped
        } else {
            effectiveROI = nil
        }

        lastInferenceDates[frame.cameraID] = evalDate

        let rawResults = try await backend.detect(
            in: frame,
            settings: activeSettings,
            regionOfInterest: effectiveROI,
            customModel: customModel,
            evaluationDate: evalDate
        )

        return rawResults.filter { $0.confidence >= activeSettings.confidenceThreshold }
    }

    // MARK: - Coordinate Conversion Helpers

    #if canImport(CoreGraphics)
    /// Converts top-left origin `NormalizedRect` to Vision's bottom-left origin `CGRect`.
    public static func visionRegionOfInterest(from rect: IPCamsCore.NormalizedRect?) -> CGRect {
        guard let rect else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let clamped = rect.clamped
        guard clamped.width > 0, clamped.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return CGRect(
            x: clamped.x,
            y: max(0.0, 1.0 - clamped.y - clamped.height),
            width: clamped.width,
            height: clamped.height
        )
    }

    /// Converts Vision's bottom-left origin `CGRect` to top-left origin `NormalizedRect`.
    public static func normalizedRect(fromVisionBox box: CGRect) -> IPCamsCore.NormalizedRect {
        let x = Double(box.origin.x)
        let y = 1.0 - Double(box.origin.y + box.height)
        let width = Double(box.width)
        let height = Double(box.height)
        return IPCamsCore.NormalizedRect(x: x, y: y, width: width, height: height).clamped
    }
    #endif
}
