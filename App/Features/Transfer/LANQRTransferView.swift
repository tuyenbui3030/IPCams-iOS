import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import IPCamsCore
import IPCamsNetwork
import SwiftUI
import UIKit

@Observable
@MainActor
private final class LANQRTransferController {
    enum SendState: Equatable {
        case idle
        case starting
        case listening
        case handshakeReceived
        case transferred(cameraCount: Int, dashboardCount: Int)
        case failed(String)
    }

    enum ReceiveState: Equatable {
        case scanning
        case connecting
        case previewReady
        case importing
        case imported(cameraCount: Int, dashboardCount: Int)
        case failed(String)
    }

    var includeCredentials: Bool = false
    var sendState: SendState = .idle
    var pairingURI: PairingURI?
    var qrCGImage: CGImage?

    var receiveState: ReceiveState = .scanning
    var manualURIInput: String = ""
    var incomingDocument: IPCamsBackupDocument?
    var replaceExistingOnImport: Bool = false
    var isScannerActive: Bool = true

    private var server: LANQRTransferServer?
    private let client = LANQRTransferClient()
    private let codec = IPCamsBackupCodec()

    func startSendServer(container: AppContainer) async {
        stopSendServer()
        sendState = .starting
        do {
            let newServer = LANQRTransferServer { [weak self] endpoint, _ in
                guard let self else {
                    return Data("{\"ok\":false}".utf8)
                }
                return try await self.handleIncomingRequest(endpoint: endpoint, container: container)
            }
            self.server = newServer
            let uri = try await newServer.start()
            self.pairingURI = uri
            self.qrCGImage = Self.generateQRCodeCGImage(from: uri.uriString)
            self.sendState = .listening
        } catch {
            self.sendState = .failed(error.localizedDescription)
        }
    }

    func stopSendServer() {
        server?.stop()
        server = nil
        pairingURI = nil
        qrCGImage = nil
        sendState = .idle
    }

    private func handleIncomingRequest(endpoint: String, container: AppContainer) async throws -> Data {
        let cameras = container.cameras
        let dashboards = container.dashboards
        let settings = container.settings
        let shouldIncludeCredentials = self.includeCredentials

        switch endpoint.lowercased() {
        case LANQRTransferLimits.handshakeEndpoint:
            self.sendState = .handshakeReceived
            let ack: [String: Any] = [
                "ok": true,
                "schemaVersion": IPCamsBackupDocument.currentSchemaVersion,
                "cameraCount": cameras.count,
                "dashboardCount": dashboards.count,
                "includesCredentials": shouldIncludeCredentials
            ]
            return try JSONSerialization.data(withJSONObject: ack, options: [.sortedKeys])

        case LANQRTransferLimits.cameraBundleEndpoint:
            var credentialsMap: [String: String] = [:]
            if shouldIncludeCredentials {
                for camera in cameras {
                    if let key = camera.credentialKeychainID,
                       let secret = try? await container.credentialStore.loadString(forKey: key) {
                        credentialsMap[key] = secret
                    }
                }
                if let tgKey = settings.telegramBotTokenKeychainID,
                   let token = try? await container.credentialStore.loadString(forKey: tgKey) {
                    credentialsMap[tgKey] = token
                }
            }

            let document = codec.makeDocument(
                cameras: cameras,
                dashboards: dashboards,
                settings: settings,
                credentials: credentialsMap,
                includeCredentials: shouldIncludeCredentials,
                redactCredentialReferences: !shouldIncludeCredentials
            )
            let encoded = try codec.encode(document)
            self.sendState = .transferred(
                cameraCount: cameras.count,
                dashboardCount: dashboards.count
            )
            return encoded

        default:
            throw LANQRTransferError.invalidRequest("Unsupported endpoint: \(endpoint)")
        }
    }

    func fetchFromPairingURIString(_ rawString: String) async {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        do {
            let uri = try PairingURI(uriString: trimmed)
            await fetchFromPairingURI(uri)
        } catch {
            receiveState = .failed("Invalid pairing URI: \(error.localizedDescription)")
        }
    }

    func fetchFromPairingURI(_ uri: PairingURI) async {
        isScannerActive = false
        receiveState = .connecting
        manualURIInput = uri.uriString

        do {
            let handshakePayload = Data("{\"client\":\"ipcams-ios\",\"version\":1}".utf8)
            _ = try await client.send(
                endpoint: LANQRTransferLimits.handshakeEndpoint,
                payload: handshakePayload,
                to: uri
            )

            let bundleData = try await client.send(
                endpoint: LANQRTransferLimits.cameraBundleEndpoint,
                payload: Data("{\"action\":\"pull\"}".utf8),
                to: uri
            )

            let document = try codec.decode(bundleData)
            incomingDocument = document
            receiveState = .previewReady
        } catch {
            receiveState = .failed(error.localizedDescription)
        }
    }

    func importIncomingDocument(into container: AppContainer) async {
        guard let document = incomingDocument else { return }
        receiveState = .importing

        do {
            if document.includesCredentials, let credentials = document.credentials {
                for (key, secret) in credentials {
                    try await container.credentialStore.saveString(secret, forKey: key)
                }
            }

            try await container.importBackup(
                cameras: document.cameras,
                dashboards: document.dashboards,
                settings: document.settings,
                replaceExisting: replaceExistingOnImport
            )

            receiveState = .imported(
                cameraCount: document.cameras.count,
                dashboardCount: document.dashboards.count
            )
        } catch {
            receiveState = .failed("Import failed: \(error.localizedDescription)")
        }
    }

    func resetReceive() {
        incomingDocument = nil
        receiveState = .scanning
        isScannerActive = true
    }

    private static func generateQRCodeCGImage(from string: String, targetSize: CGFloat = 512) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let scale = max(1.0, floor(targetSize / max(extent.width, extent.height)))
        let scaledWidth = Int(extent.width * scale)
        let scaledHeight = Int(extent.height * scale)

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        guard let baseCGImage = ciContext.createCGImage(outputImage, from: extent) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let bitmapContext = CGContext(
            data: nil,
            width: scaledWidth,
            height: scaledHeight,
            bitsPerComponent: 8,
            bytesPerRow: scaledWidth,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return baseCGImage
        }

        bitmapContext.interpolationQuality = .none
        bitmapContext.draw(baseCGImage, in: CGRect(x: 0, y: 0, width: scaledWidth, height: scaledHeight))
        return bitmapContext.makeImage()
    }
}

public struct LANQRTransferView: View {
    public enum TransferMode: String, CaseIterable, Identifiable {
        case send = "Send via QR"
        case receive = "Receive via QR"

        public var id: String { rawValue }
    }

    private let container: AppContainer
    private let initialPairingURI: PairingURI?

    @Environment(\.dismiss) private var dismiss
    @State private var mode: TransferMode
    @State private var controller = LANQRTransferController()
    @State private var copiedFeedback: Bool = false

    public init(container: AppContainer, initialPairingURI: PairingURI? = nil) {
        self.container = container
        self.initialPairingURI = initialPairingURI
        _mode = State(initialValue: initialPairingURI == nil ? .send : .receive)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Picker("Transfer Mode", selection: $mode) {
                        ForEach(TransferMode.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)

                    if mode == .send {
                        sendModeContent
                    } else {
                        receiveModeContent
                    }
                }
                .padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("LAN QR Transfer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        controller.stopSendServer()
                        dismiss()
                    }
                }
            }
            .onChange(of: mode) { _, newMode in
                if newMode == .send {
                    controller.isScannerActive = false
                    Task {
                        await controller.startSendServer(container: container)
                    }
                } else {
                    controller.stopSendServer()
                    if controller.incomingDocument == nil {
                        controller.isScannerActive = true
                    }
                }
            }
            .task {
                if let initialPairingURI {
                    await controller.fetchFromPairingURI(initialPairingURI)
                } else if mode == .send {
                    await controller.startSendServer(container: container)
                }
            }
            .onDisappear {
                controller.stopSendServer()
                controller.isScannerActive = false
            }
        }
    }

    // MARK: - Send Mode

    private var sendModeContent: some View {
        VStack(spacing: 16) {
            VStack(spacing: 12) {
                if let qrCGImage = controller.qrCGImage {
                    Image(decorative: qrCGImage, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 230, height: 230)
                        .padding(16)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                            .frame(width: 262, height: 262)
                        if controller.sendState == .starting {
                            ProgressView("Starting encrypted LAN server…")
                        } else {
                            Image(systemName: "qrcode")
                                .font(.system(size: 56))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                sendStatusBadge

                if let uri = controller.pairingURI {
                    VStack(spacing: 4) {
                        Text("Encrypted AES-256-GCM over Local Wi-Fi")
                            .font(.caption.weight(.semibold))
                        Text("\(uri.host):\(uri.port)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        UIPasteboard.general.string = uri.uriString
                        copiedFeedback = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            copiedFeedback = false
                        }
                    } label: {
                        Label(
                            copiedFeedback ? "Pairing URI Copied" : "Copy Pairing URI",
                            systemImage: copiedFeedback ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: $controller.includeCredentials) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Include Camera Credentials & Tokens")
                            .font(.subheadline.weight(.medium))
                        Text("Passwords and Telegram bot tokens are encrypted end-to-end with the QR session key.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                HStack {
                    Label("\(container.cameras.count) Cameras", systemImage: "video.fill")
                    Spacer()
                    Label("\(container.dashboards.count) Dashboards", systemImage: "square.grid.2x2.fill")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button {
                        Task {
                            await controller.startSendServer(container: container)
                        }
                    } label: {
                        Label("Regenerate Key & QR", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    if controller.pairingURI != nil {
                        Button(role: .destructive) {
                            controller.stopSendServer()
                        } label: {
                            Text("Stop")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding()
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    @ViewBuilder
    private var sendStatusBadge: some View {
        switch controller.sendState {
        case .idle:
            Label("Server stopped", systemImage: "pause.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        case .starting:
            Label("Binding local Wi-Fi socket…", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.blue)
        case .listening:
            Label("Waiting for another device to scan…", systemImage: "wave.3.right.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
        case .handshakeReceived:
            Label("Receiver connected — preparing bundle…", systemImage: "lock.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
        case let .transferred(cameras, dashboards):
            Label("Sent \(cameras) cameras & \(dashboards) dashboards", systemImage: "checkmark.seal.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.green)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - Receive Mode

    private var receiveModeContent: some View {
        VStack(spacing: 16) {
            QRScannerView(isScanning: controller.isScannerActive) { scannedString in
                Task {
                    await controller.fetchFromPairingURIString(scannedString)
                }
            }

            // Manual URI paste fallback
            VStack(alignment: .leading, spacing: 10) {
                Text("Manual Pairing URI Fallback")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("ipcams://pair?v=1&...", text: $controller.manualURIInput)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption.monospaced())

                    Button("Paste") {
                        if let text = UIPasteboard.general.string {
                            controller.manualURIInput = text
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    Task {
                        await controller.fetchFromPairingURIString(controller.manualURIInput)
                    }
                } label: {
                    Label("Connect & Decrypt", systemImage: "lock.open.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.manualURIInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            receiveStatusSection
        }
    }

    @ViewBuilder
    private var receiveStatusSection: some View {
        switch controller.receiveState {
        case .scanning:
            EmptyView()

        case .connecting:
            HStack(spacing: 10) {
                ProgressView()
                Text("Verifying AES-GCM session & downloading configuration…")
                    .font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

        case .previewReady, .importing:
            if let doc = controller.incomingDocument {
                incomingPreviewCard(doc)
            }

        case let .imported(cameras, dashboards):
            VStack(spacing: 10) {
                Label("Imported \(cameras) cameras & \(dashboards) dashboards", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)

                Button("Scan Another Device") {
                    controller.resetReceive()
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

        case let .failed(message):
            VStack(spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)

                Button("Resume QR Scanner") {
                    controller.resetReceive()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func incomingPreviewCard(_ document: IPCamsBackupDocument) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Incoming Configuration", systemImage: "tray.and.arrow.down.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if document.includesCredentials {
                    Label("With Credentials", systemImage: "key.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }

            HStack {
                Text("\(document.cameras.count) Cameras")
                Text("•")
                Text("\(document.dashboards.count) Dashboards")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if !document.cameras.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(document.cameras.prefix(5)) { cam in
                        HStack {
                            Image(systemName: "video")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(cam.name)
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text(cam.homeEndpoint.host)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if document.cameras.count > 5 {
                        Text("+ \(document.cameras.count - 5) more")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Picker("Import Mode", selection: $controller.replaceExistingOnImport) {
                Text("Merge with Existing").tag(false)
                Text("Replace All Existing").tag(true)
            }
            .pickerStyle(.segmented)

            HStack(spacing: 10) {
                Button("Cancel") {
                    controller.resetReceive()
                }
                .buttonStyle(.bordered)

                Button {
                    Task {
                        await controller.importIncomingDocument(into: container)
                    }
                } label: {
                    if controller.receiveState == .importing {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else {
                        Text("Import Now")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.receiveState == .importing)
            }
        }
        .padding()
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
