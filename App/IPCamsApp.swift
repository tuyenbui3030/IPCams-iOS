import Combine
import IPCamsCore
import IPCamsMedia
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@main
struct IPCamsApp: App {
    @State private var container = AppContainer()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootShellView(container: container)
                .preferredColorScheme(container.settings.darkModeOnly ? .dark : nil)
                .tint(Color(red: 0.22, green: 0.74, blue: 0.97))
                .task {
                    await container.reloadAll()
                    await container.seedScreenshotDemoIfNeeded()
                    applyIdleTimer(keepAwake: container.settings.keepScreenAwake)
                    applyScreenshotLandscapeIfNeeded()
                }
                .onOpenURL { url in
                    container.handleOpenURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhaseChange(newPhase)
                }
                .onChange(of: container.settings.keepScreenAwake) { _, keepAwake in
                    applyIdleTimer(keepAwake: keepAwake)
                }
        }
    }

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .background:
            container.appLockManager.recordBackgrounded()
            for controller in container.sessionManager.controllers.values {
                controller.directRenderer.setInBackground(true)
            }
        case .active:
            container.appLockManager.handleForegrounded(appLockEnabled: container.settings.appLockEnabled)
            applyIdleTimer(keepAwake: container.settings.keepScreenAwake)
            for controller in container.sessionManager.controllers.values {
                controller.directRenderer.setInBackground(false)
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private func applyIdleTimer(keepAwake: Bool) {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = keepAwake
        #endif
    }

    private func applyScreenshotLandscapeIfNeeded() {
        #if canImport(UIKit)
        guard ProcessInfo.processInfo.arguments.contains("--screenshot-landscape") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                let preferences = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .landscapeRight)
                windowScene.requestGeometryUpdate(preferences) { _ in }
            }
        }
        #endif
    }
}

// MARK: - Root Adaptive Navigation Shell

private struct RootShellView: View {
    @Bindable var container: AppContainer
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var isScreenDimmed = false
    @State private var lastInteractionAt = Date()
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly

    private let idleCheckTimer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Group {
                if horizontalSizeClass == .regular {
                    iPadSplitView
                } else {
                    iPhoneTabView
                }
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    registerUserActivity()
                }
            )

            if isScreenDimmed && container.settings.dimScreenOnIdle {
                Color.black.opacity(0.68)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        registerUserActivity()
                    }
                    .overlay(alignment: .bottom) {
                        Label("Tap to brighten", systemImage: "sun.max.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 40)
                    }
                    .transition(.opacity)
            }

            if container.settings.appLockEnabled && container.appLockManager.isLocked {
                AppLockOverlayView(
                    appLockManager: container.appLockManager,
                    biometricEnabled: container.settings.biometricEnabled
                )
                .transition(.opacity)
                .zIndex(100)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isScreenDimmed)
        .animation(.easeInOut(duration: 0.2), value: container.appLockManager.isLocked)
        .onReceive(idleCheckTimer) { now in
            guard container.settings.dimScreenOnIdle,
                  container.selectedTab == .live,
                  !(container.settings.appLockEnabled && container.appLockManager.isLocked) else {
                if isScreenDimmed { isScreenDimmed = false }
                return
            }
            if now.timeIntervalSince(lastInteractionAt) >= 60 {
                isScreenDimmed = true
            }
        }
        .onChange(of: container.selectedTab) { _, _ in
            registerUserActivity()
        }
        .onChange(of: container.isLiveImmersiveMode) { _, immersive in
            if immersive {
                columnVisibility = .detailOnly
            }
        }
        .sheet(
            isPresented: Binding(
                get: { container.pendingPairingURI != nil || container.presentTransferSheetForDemo },
                set: { isPresented in
                    if !isPresented {
                        container.pendingPairingURI = nil
                        container.presentTransferSheetForDemo = false
                    }
                }
            )
        ) {
            LANQRTransferView(
                container: container,
                initialPairingURI: container.pendingPairingURI
            )
        }
    }

    private var iPhoneTabView: some View {
        TabView(selection: $container.selectedTab) {
            LiveDashboardView(container: container)
                .tabItem {
                    Label("Live", systemImage: "video.fill")
                }
                .tag(AppTab.live)

            CameraListView(container: container)
                .tabItem {
                    Label("Cameras", systemImage: "camera.metering.center.weighted")
                }
                .tag(AppTab.cameras)

            EventsCenterView(container: container)
                .tabItem {
                    Label("Events", systemImage: "bell.badge.fill")
                }
                .tag(AppTab.events)

            SettingsView(container: container)
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
                .tag(AppTab.settings)
        }
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarBackground(Color(red: 0.06, green: 0.08, blue: 0.11).opacity(0.95), for: .tabBar)
    }

    private var iPadSplitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: Binding(
                get: { container.selectedTab },
                set: { if let tab = $0 { container.selectedTab = tab } }
            )) {
                Section("Monitor") {
                    Label("Live View", systemImage: "video.fill")
                        .tag(AppTab.live)
                    Label("Cameras (\(container.cameras.count))", systemImage: "camera.metering.center.weighted")
                        .tag(AppTab.cameras)
                    Label("Events (\(container.events.count))", systemImage: "bell.badge.fill")
                        .tag(AppTab.events)
                    Label("Settings", systemImage: "gearshape.fill")
                        .tag(AppTab.settings)
                }

                if !container.dashboards.isEmpty {
                    Section("Dashboards") {
                        ForEach(container.dashboards) { dashboard in
                            Button {
                                container.selectedDashboardID = dashboard.id
                                container.selectedTab = .live
                            } label: {
                                HStack {
                                    Label(dashboard.name, systemImage: "square.grid.2x2")
                                    Spacer()
                                    if container.selectedDashboardID == dashboard.id && container.selectedTab == .live {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tint)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("IPCams")
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.05, green: 0.07, blue: 0.10))
        } detail: {
            switch container.selectedTab {
            case .live:
                LiveDashboardView(container: container)
            case .cameras:
                CameraListView(container: container)
            case .events:
                EventsCenterView(container: container)
            case .settings:
                SettingsView(container: container)
            }
        }
    }

    private func registerUserActivity() {
        lastInteractionAt = Date()
        if isScreenDimmed {
            isScreenDimmed = false
        }
    }
}

// MARK: - App Lock Overlay

private struct AppLockOverlayView: View {
    let appLockManager: AppLockManager
    let biometricEnabled: Bool

    @State private var pinInput: String = ""
    @State private var errorMessage: String?
    @State private var isUnlocking = false

    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.05, blue: 0.08)
                .ignoresSafeArea()

            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(.tint)

                    Text("IPCams Locked")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)

                    Text(appLockManager.hasPINConfigured ? "Enter your PIN or use biometrics to unlock." : "Authenticate to unlock your cameras.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if appLockManager.hasPINConfigured {
                    HStack(spacing: 14) {
                        ForEach(0..<max(4, min(8, max(4, pinInput.count))), id: \.self) { index in
                            Circle()
                                .fill(index < pinInput.count ? Color.accentColor : Color.white.opacity(0.2))
                                .frame(width: 14, height: 14)
                        }
                    }
                    .padding(.vertical, 6)

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    pinKeypad
                } else if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if biometricEnabled && appLockManager.biometricAvailability() != .none {
                    Button {
                        Task { await attemptBiometrics() }
                    } label: {
                        Label(biometricButtonTitle, systemImage: biometricIconName)
                            .font(.headline)
                            .frame(maxWidth: 240)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isUnlocking)
                }
            }
            .padding(24)
        }
        .task {
            if biometricEnabled && appLockManager.biometricAvailability() != .none {
                await attemptBiometrics()
            }
        }
    }

    private var pinKeypad: some View {
        let rows: [[String]] = [
            ["1", "2", "3"],
            ["4", "5", "6"],
            ["7", "8", "9"],
            ["⌫", "0", "✓"]
        ]
        return VStack(spacing: 12) {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 18) {
                    ForEach(row, id: \.self) { key in
                        Button {
                            handleKeyPress(key)
                        } label: {
                            Text(key)
                                .font(.title2.weight(.medium))
                                .foregroundStyle(.white)
                                .frame(width: 68, height: 68)
                                .background(Color.white.opacity(0.08), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func handleKeyPress(_ key: String) {
        errorMessage = nil
        switch key {
        case "⌫":
            if !pinInput.isEmpty {
                pinInput.removeLast()
            }
        case "✓":
            Task { await verifyEnteredPIN() }
        default:
            if pinInput.count < 8 {
                pinInput.append(key)
                if pinInput.count >= 4 && pinInput.count == 4 {
                    // Allow user to tap ✓ for 4-8 digit PINs or auto-verify at 6+ if desired
                }
            }
        }
    }

    private func verifyEnteredPIN() async {
        guard !pinInput.isEmpty else { return }
        isUnlocking = true
        defer { isUnlocking = false }
        do {
            let valid = try await appLockManager.verifyPIN(pinInput)
            if !valid {
                pinInput = ""
                errorMessage = "Incorrect PIN (\(appLockManager.failedAttemptCount) failed)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func attemptBiometrics() async {
        isUnlocking = true
        defer { isUnlocking = false }
        do {
            let ok = try await appLockManager.unlockWithBiometrics()
            if !ok {
                errorMessage = "Biometric authentication failed."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private var biometricButtonTitle: String {
        switch appLockManager.biometricAvailability() {
        case .faceID: return "Unlock with Face ID"
        case .touchID: return "Unlock with Touch ID"
        case .opticID: return "Unlock with Optic ID"
        case .none: return "Unlock"
        }
    }

    private var biometricIconName: String {
        switch appLockManager.biometricAvailability() {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .none: return "lock.open.fill"
        }
    }
}
