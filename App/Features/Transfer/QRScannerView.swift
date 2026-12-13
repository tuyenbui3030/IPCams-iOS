import AVFoundation
import SwiftUI
import UIKit

public struct QRScannerView: View {
    private let isScanning: Bool
    private let onCodeScanned: (String) -> Void

    @State private var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var cameraAvailable: Bool = AVCaptureDevice.default(for: .video) != nil

    public init(
        isScanning: Bool = true,
        onCodeScanned: @escaping (String) -> Void
    ) {
        self.isScanning = isScanning
        self.onCodeScanned = onCodeScanned
    }

    public var body: some View {
        ZStack {
            if !cameraAvailable {
                unavailableView(
                    title: "Camera Unavailable",
                    systemImage: "camera.metering.unknown",
                    message: "No video camera is available on this device. Paste the ipcams://pair URI below instead.",
                    showSettingsButton: false
                )
            } else {
                switch authorizationStatus {
                case .authorized:
                    QRCameraPreviewRepresentable(
                        isScanning: isScanning,
                        onCodeScanned: onCodeScanned
                    )
                    .overlay(scannerReticle)

                case .notDetermined:
                    unavailableView(
                        title: "Camera Permission Needed",
                        systemImage: "qrcode.viewfinder",
                        message: "Allow camera access to scan a pairing QR code from your other device.",
                        showSettingsButton: false
                    ) {
                        Button("Allow Camera Access") {
                            requestAccess()
                        }
                        .buttonStyle(.borderedProminent)
                    }

                case .denied, .restricted:
                    unavailableView(
                        title: "Camera Access Denied",
                        systemImage: "camera.badge.ellipsis",
                        message: "Enable Camera access for IPCams in iOS Settings or paste the pairing URI manually below.",
                        showSettingsButton: true
                    )

                @unknown default:
                    unavailableView(
                        title: "Camera Unavailable",
                        systemImage: "exclamationmark.triangle",
                        message: "Use the manual URI input below to pair.",
                        showSettingsButton: false
                    )
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 240)
        .background(Color.black.opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task {
            cameraAvailable = AVCaptureDevice.default(for: .video) != nil
            authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
            if cameraAvailable && authorizationStatus == .notDetermined {
                requestAccess()
            }
        }
    }

    private var scannerReticle: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isScanning ? Color.accentColor : Color.secondary.opacity(0.6),
                    style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                )
                .frame(width: 170, height: 170)

            VStack {
                Spacer()
                Text(isScanning ? "Align QR code inside frame" : "Scanner paused")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 10)
            }
        }
        .allowsHitTesting(false)
    }

    private func unavailableView<Actions: View>(
        title: String,
        systemImage: String,
        message: String,
        showSettingsButton: Bool,
        @ViewBuilder extraActions: () -> Actions = { EmptyView() }
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            extraActions()

            if showSettingsButton {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding()
    }

    private func requestAccess() {
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            authorizationStatus = granted ? .authorized : AVCaptureDevice.authorizationStatus(for: .video)
        }
    }
}

private final class QRCameraPreviewContainerView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        // swiftlint:disable:next force_cast
        layer as! AVCaptureVideoPreviewLayer
    }
}

private struct QRCameraPreviewRepresentable: UIViewRepresentable {
    let isScanning: Bool
    let onCodeScanned: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCodeScanned: onCodeScanned)
    }

    func makeUIView(context: Context) -> QRCameraPreviewContainerView {
        let view = QRCameraPreviewContainerView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.configureSession(for: view.previewLayer)
        context.coordinator.setScanning(isScanning)
        return view
    }

    func updateUIView(_ uiView: QRCameraPreviewContainerView, context: Context) {
        context.coordinator.onCodeScanned = onCodeScanned
        context.coordinator.setScanning(isScanning)
    }

    static func dismantleUIView(_ uiView: QRCameraPreviewContainerView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        var onCodeScanned: (String) -> Void

        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "com.ipcams.qrscanner.session")
        private var isConfigured = false
        private var shouldBeRunning = true
        private var lastScannedValue: String?
        private var lastScannedAt: Date = .distantPast

        init(onCodeScanned: @escaping (String) -> Void) {
            self.onCodeScanned = onCodeScanned
        }

        func configureSession(for previewLayer: AVCaptureVideoPreviewLayer) {
            previewLayer.session = session
            sessionQueue.async { [weak self] in
                guard let self, !self.isConfigured else { return }
                self.session.beginConfiguration()
                self.session.sessionPreset = .high

                if let device = AVCaptureDevice.default(for: .video),
                   let input = try? AVCaptureDeviceInput(device: device),
                   self.session.canAddInput(input) {
                    self.session.addInput(input)
                }

                let output = AVCaptureMetadataOutput()
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    if output.availableMetadataObjectTypes.contains(.qr) {
                        output.metadataObjectTypes = [.qr]
                    }
                }

                self.session.commitConfiguration()
                self.isConfigured = true
                if self.shouldBeRunning && !self.session.isRunning {
                    self.session.startRunning()
                }
            }
        }

        func setScanning(_ scanning: Bool) {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                self.shouldBeRunning = scanning
                guard self.isConfigured else { return }
                if scanning && !self.session.isRunning {
                    self.session.startRunning()
                } else if !scanning && self.session.isRunning {
                    self.session.stopRunning()
                }
            }
        }

        func teardown() {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                self.shouldBeRunning = false
                if self.session.isRunning {
                    self.session.stopRunning()
                }
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard shouldBeRunning,
                  let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let value = readable.stringValue,
                  !value.isEmpty else {
                return
            }

            let now = Date()
            if value == lastScannedValue && now.timeIntervalSince(lastScannedAt) < 2.0 {
                return
            }
            lastScannedValue = value
            lastScannedAt = now
            onCodeScanned(value)
        }
    }
}
