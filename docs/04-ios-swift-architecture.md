# 04. Native iOS Architectural Blueprint (iOS 17+ / Swift 5.10 & Swift 6 Ready)

This document translates the product requirements ([01-product-business-flows.md](01-product-business-flows.md)), technical deep dive ([02-technical-architecture.md](02-technical-architecture.md)), and Android implementation blueprint ([03-implementation-blueprint.md](03-implementation-blueprint.md)) into a **native Apple-platform architecture** for **IPCams iOS** (iPhone & iPad, iOS 17.0+, Swift 5.10 with Swift 6 strict-concurrency readiness).

---

## 1. Framework Mapping: Android (`tinyCam` / Blueprint) → Apple Native

| Layer / Capability | Android Architecture (`docs/02`, `docs/03`) | Native Apple / iOS 17+ Equivalent | Architectural Notes |
| :--- | :--- | :--- | :--- |
| **UI & Multi-Cam Grid** | Jetpack Compose (Material 3) + `AndroidView(SurfaceView)` + `<ViewStub>` lazy overlays | **SwiftUI** (`@Observable`, `LazyVGrid`) + `UIViewRepresentable` + lazy conditional overlays | Adaptive layouts for iPhone & iPad (`1` up to `5×5` / asymmetric `1b4s`, `1b12s`), pinch-to-zoom (`8×`) via `UIScrollView` / SwiftUI `MagnifyGesture`. |
| **Networking & Transport** | Pure-Kotlin `RtspClient` + OkHttp + `WifiManager.MulticastLock` | **`Network.framework`** (`NWConnection`, `NWListener`, `NWBrowser`, `NWMulticastGroup`) + **`URLSession`** | `NWConnection` provides zero-overhead TCP/UDP/TLS sockets and NWProtocol callbacks without BSD socket boilerplate. |
| **RTSP / RTP / SDP Engine** | Dual Engine: Pure-Kotlin `RtspClient` + FFmpeg `ProtocolNative` | **Native Swift `RTSPClient`** (TCP interleaved + UDP + Multicast) + Digest/Basic Auth (`CryptoKit` MD5/SHA-256) | Parses SDP (`H.264`, `H.265`, `AAC`, `Opus`, `G.711`, `application/vnd.onvif.metadata`) and depacketizes RTP directly into NALUs. |
| **Tier 1 Video Decode (Zero-Copy GPU)** | `MediaCodec` Direct `Surface` (`AdvancedSurfaceView`) | **`AVSampleBufferDisplayLayer`** (`AVSampleBufferVideoRenderer` on iOS 17+) | Accepts `CMSampleBuffer` containing AVCC/HVCC length-prefixed NALUs; hardware-decoded and composited directly on GPU with zero CPU pixel copy. |
| **Tier 2 Video Decode (HW → Pixel Buffer)** | `MediaCodec` ByteBuffer + `libswscale` → `RGB_565` `Bitmap` | **VideoToolbox** (`VTDecompressionSession`) → `CVPixelBuffer` (`IOSurface`-backed `CVPixelBufferPool`) | Used when CPU/GPU pixel access is required (Motion Detection, CoreML/Vision AI, Snapshot, Timestamp burn-in). |
| **Tier 3 Video Decode (SW Fallback)** | FFmpeg `VideoCodecNative` (`libffmpeg.so`) | **`ImageIO`** (`CGImageSource` for MJPEG) + optional FFmpeg XCFramework fallback | 8-second hardware watchdog transitions failing/unsupported streams cleanly; 30-second stall watchdog triggers codec/session reset. |
| **Zero-GC Frame Pool** | `ArrayDeque<mq3>` (`I0` Free ↔ `G0` Ready) + `kg0` byte reuse | Pre-allocated **`RingFramePool`** (`OSAllocatedUnfairLock` / actor) + `CVPixelBufferPool` + `CMBlockBuffer` | Avoids per-frame heap churn across 9–25 concurrent streams; implements Power-Safe I-frame-only mode, GOP flush, and drop-until-IDR backpressure. |
| **Audio (1-Way, 2-Way PTT, Background)** | `AudioTrack` / `AudioRecord` / OpenAL AEC (`libopenal_aec.so`) | **`AVAudioEngine`** + **`AVSampleBufferAudioRenderer`** + **`AVAudioSession`** (`.voiceChat` for AEC) | Hardware acoustic echo cancellation via `.voiceChat` mode; squelch gate + gain amplification; `MPNowPlayingInfoCenter` for background monitor. |
| **Recording (Passthrough MP4)** | Media3 `Muxer` (`ek6` passthrough NAL + `jk6` fan-out upload) | **`AVAssetWriter`** (`outputSettings: nil`, `sourceFormatHint: CMFormatDescription`) | Writes compressed H.264/H.265 `CMSampleBuffer` directly to `.mp4`/`.mov` with ~0% CPU encode cost; circular pre-recording buffer (`CMSampleBuffer` ring). |
| **Replay Player** | Media3 `ExoPlayer` + `ReplayMediaSourceHandler` | **`AVPlayer`** (`AVAssetResourceLoaderDelegate`) / **`AVSampleBufferRenderSynchronizer`** | Unified replay interface across Local MP4, ONVIF Profile G RTSP replay, and NVR/Cloud adapters. |
| **Motion Detection (4-Layer)** | `bt3` (3s warmup, 2 Hz, `16×9` bitmask, 2-frame debounce, ROI) | **Accelerate (`vImage`)** / **Metal** luma downscale + diff on `CVPixelBuffer` | Computes `16×9` grid activation mask and motion ROI `CGRect` at 2 Hz without allocating `UIImage` per frame. |
| **On-Device AI** | Google AI Edge LiteRT (`libLiteRt.so`) | **Vision** (`VNCoreMLRequest`, `VNDetectHumanRectanglesRequest`, `VNDetectAnimalRectanglesRequest`, `VNDetectFaceRectanglesRequest`) + **CoreML** | Runs on Apple Neural Engine (ANE) / GPU / CPU; supports continuous mode or Motion-ROI-gated inference. |
| **LAN Discovery & ONVIF** | UDP Multicast `239.255.255.250:3702` + SOAP | `NWMulticastGroup` / `NWConnectionGroup` (WS-Discovery) + `NWBrowser` (Bonjour) + ONVIF SOAP XML parser | Requires Local Network permission and Apple Multicast entitlement for raw UDP multicast. |
| **Security & LAN QR Crypto** | Android Keystore + `BiometricPrompt` + AES-GCM (`em5`) | **Keychain Services** (`SecItem*`) + **LocalAuthentication** (`LAContext`) + **`CryptoKit`** (`AES.GCM`) | `AES.GCM` with 12-byte random nonce and endpoint path AAD (`<endpoint>` / `<endpoint>-response`) for `ipcams://pair`. |
| **PiP & Background Execution** | Android PiP + `OverlayService` + `:Background` Process | **`AVPictureInPictureController`** (`ContentSource(sampleBufferDisplayLayer:)`) + `UIBackgroundModes: audio` + `BGProcessingTask` | Strictly scoped to Apple lifecycle rules (no background video UI rendering without PiP). |

---

## 2. Package & App Module Architecture

The repository splits domain logic into four SwiftPM library targets under `Packages/` and an iOS application target under `App/` generated via `project.yml` (XcodeGen):

```text
IPCams/
├── Package.swift                              # SwiftPM manifest (iOS 17+, macOS 14+, Swift 5.10)
├── project.yml                                # XcodeGen spec -> IPCams.xcodeproj (com.ipcams.ios)
├── App/
│   ├── Info.plist                             # Permissions, Bonjour, ATS, Background audio, ipcams://
│   ├── IPCamsApp.swift                        # @main SwiftUI App, lifecycle & PiP coordination
│   ├── DI/                                    # Dependency container wiring Core/Network/Media/Analytics
│   ├── Features/                              # LiveView (1..25 grid), Cameras/ONVIF Wizard, Events, Transfer, Settings
│   └── Resources/
│       ├── Assets.xcassets/                   # AppIcon, AccentColor
│       └── vendors.json                       # Vendor & model template database (basedOn inheritance)
├── Packages/
│   ├── IPCamsCore/                            # Models, VendorDB, Keychain/CryptoKit, Logging, Persistence
│   ├── IPCamsNetwork/                         # NWConnection RTSP/RTP/SDP, Digest Auth, TLS policy, ONVIF WS-Discovery & SOAP, LAN QR HTTP
│   ├── IPCamsMedia/                           # RingFramePool, AVCC/HVCC packetizer, AVSampleBufferDisplayLayer, VideoToolbox, AVAssetWriter, AVAudioEngine, PiP
│   └── IPCamsAnalytics/                       # 4-layer MotionDetector (vImage), Vision/CoreML ObjectDetector, EventPipeline
└── docs/
    └── 04-ios-swift-architecture.md
```

### Dependency DAG

```mermaid
flowchart BT
    Core["IPCamsCore\n(Models, CryptoKit, Keychain, VendorDB)"]
    Net["IPCamsNetwork\n(Network.framework, RTSP/RTP, ONVIF, LAN Scanner)"]
    Media["IPCamsMedia\n(AVSampleBufferDisplayLayer, VideoToolbox, AVAssetWriter, AVAudioEngine, PiP)"]
    Analytics["IPCamsAnalytics\n(Accelerate Motion 16x9, Vision/CoreML)"]
    App["App (IPCams)\n(SwiftUI, DI, Features, Assets, vendors.json)"]

    Net --> Core
    Media --> Core
    Media --> Net
    Analytics --> Core
    Analytics --> Media
    App --> Core
    App --> Net
    App --> Media
    App --> Analytics
```

---

## 3. End-to-End Video, Audio & Analytics Data Flow

```mermaid
flowchart LR
    subgraph Transport["1. Transport (IPCamsNetwork)"]
        RTSP["Swift RTSPClient\nTCP Interleaved / UDP / Multicast"]
        MJPEG["HTTP MJPEG / Snapshot\nURLSession + Digest Auth"]
        ONVIF["ONVIF SOAP & Metadata\nProfile S/G + WS-Discovery"]
    end

    subgraph Pool["2. Per-Camera Coordinator (IPCamsMedia)"]
        NAL["Annex-B -> AVCC/HVCC\nParameter Set Extractor\n(VPS/SPS/PPS)"]
        RING["Zero-GC RingFramePool\nFree <-> Ready Queues\nPower-Safe I-Frame Gate\nDrop-until-IDR"]
    end

    subgraph Decode["3. 3-Tier Decode & Render"]
        T1["Tier 1: AVSampleBufferDisplayLayer\n(Zero-copy GPU via CMSampleBuffer)"]
        T2["Tier 2: VTDecompressionSession\n(CVPixelBufferPool -> IOSurface)"]
        T3["Tier 3: ImageIO / SW Fallback\n(MJPEG & 8s Watchdog Recovery)"]
    end

    subgraph Sidecars["4. Recording & Analytics"]
        REC["AVAssetWriter Passthrough\n(Compressed CMSampleBuffer + Pre-roll)"]
        MD["MotionDetector (IPCamsAnalytics)\n3s Warmup -> 2Hz -> 16x9 -> 2-Frame Debounce"]
        AI["Vision / CoreML\n(Person, Pet, Vehicle, Face on ROI)"]
    end

    RTSP & MJPEG --> NAL --> RING
    ONVIF -.->|"Metadata Events"| MD
    RING -->|"Live View (no pixel processing)"| T1
    RING -->|"MD / AI / Snapshot / Timestamp"| T2
    T2 -->|"8s HW Failure / MJPEG"| T3
    RING -->|"Compressed NAL CMSampleBuffer"| REC
    T2 -->|"CVPixelBuffer (Luma Plane)"| MD -->|"ROI CGRect"| AI
```

### Key Runtime Behaviors Translated from `docs/02`

1. **Zero-GC Frame Pool & Backpressure (`RingFramePool`):**
   - Each camera stream owns a pre-allocated ring of reusable buffer slots (`Free` queue ↔ `Ready` queue) synchronized via `OSAllocatedUnfairLock` (to avoid `Task` allocation overhead on hot RTP callbacks).
   - **Power-Safe Mode:** Discards non-IDR frames prior to enqueueing (`guard packet.isKeyFrame else { return }`), reducing decode/GPU power to ~0.5–1 fps.
   - **GOP Flush & Drop-until-IDR:** When an IDR keyframe arrives while older queued frames remain unconsumed, the pool flushes stale frames immediately. If the free pool exhausts because decoding lags network ingest, a `dropUntilKeyFrame` latch drops all delta frames until the next IDR arrives.
2. **8-Second Hardware Watchdog & 30-Second Stall Recovery:**
   - If `AVSampleBufferDisplayLayer` or `VTDecompressionSession` receives packets for 8 seconds without emitting a decoded frame (or enters `.failed`), the stream controller triggers a reset / Tier-3 software fallback.
   - If no frames arrive from the transport for 30 seconds, the RTSP session increments its `streamEpoch`, flushes display layers, and reconnects with exponential backoff.
3. **Viewport-Aware Stream Profile (`Auto` / `Main` / `Sub`):**
   - Multi-camera grids (`>= 4` tiles) automatically select `Sub` stream (`RTSP2` / `subStreamPath`) when the tile is unzoomed, and seamlessly switch to `Main` stream when expanded to single-camera fullscreen or pinched beyond `2.0×`.

---

## 4. Security, Persistence & LAN QR Transfer

1. **Credential Storage (`KeychainStore` in `IPCamsCore`):**
   - Camera passwords, RTSP tokens, and Cloud OAuth tokens are stored exclusively in the iOS Keychain (`SecItemAdd` / `SecItemUpdate`) with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (never written unencrypted to `UserDefaults` or `.ipcams` plain backups unless user explicitly chooses encrypted export).
2. **App Lock (`LocalAuthentication`):**
   - Uses `LAContext.canEvaluatePolicy(.deviceOwnerAuthentication, error:)` supporting Face ID, Touch ID, and device passcode fallback, plus an optional in-app PIN stored as a salted hash in Keychain.
3. **LAN QR Encrypted Transfer (`CryptoKit` + `NWListener`):**
   - Replicates the exact `tinyCam` AEAD pairing model without self-signed TLS headaches on `192.168.x.x`:
     - Sender starts an ephemeral HTTP server (`NWListener` on LAN) and displays QR code `ipcams://pair?v=1&host=<ip>&port=<port>&sid=<sessionId>&k=<base64urlKey>`.
     - Every request `POST /v1/<endpoint>` encrypts payload with `CryptoKit.AES.GCM.seal(plaintext, using: symmetricKey, nonce: AES.GCM.Nonce(), authenticating: Data("<endpoint>".utf8))`.
     - Responses use AAD `Data("<endpoint>-response".utf8)` to prevent cross-endpoint replay.
     - Wire frame: `[sessionId (16B) || nonce (12B) || ciphertext || tag (16B)]`. HTTP redirects are disabled and response bodies capped at `4096` bytes during pairing handshake.

---

## 5. Apple-Specific Pitfalls Checklist (Read Before Coding)

Every item below prevents real-world crashes, black screens, or App Store rejections on iOS:

### 5.1 AVCC / HVCC 4-Byte Length Prefixes vs. Annex-B Start Codes
- **Pitfall:** RTSP/RTP (RFC 6184 for H.264, RFC 7798 for H.265) and FFmpeg output **Annex-B** byte streams (`0x00 0x00 0x00 0x01` or `0x00 0x00 0x01` start codes). Apple's `CMVideoFormatDescription`, `VTDecompressionSession`, and `AVSampleBufferDisplayLayer` **silently fail or produce corrupted decode errors (`kVTInvalidSessionErr` / `-12909`)** if fed Annex-B frames.
- **Fix:** Strip Annex-B start codes from every NALU, extract parameter sets (`SPS`/`PPS` for H.264, `VPS`/`SPS`/`PPS` for H.265) out of the frame payload, and prepend a **4-byte big-endian (`UInt32.bigEndian`) NALU payload length** before each slice NALU inside `CMBlockBuffer`.

### 5.2 HEVC `VPS + SPS + PPS` via `CMVideoFormatDescriptionCreateFromHEVCParameterSets`
- **Pitfall:** Unlike Android (`csd-0 = [VPS + SPS + PPS]` concatenated in one `ByteBuffer`), iOS **forbids** concatenated parameter sets in one buffer and requires separate pointers for each parameter set.
- **Fix:**
  - Strip start codes from `VPS`, `SPS`, `PPS` (and `SEI` if present—do not pass SEI as a parameter set).
  - Call `CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3, parameterSetPointers: [vpsPtr, spsPtr, ppsPtr], parameterSetSizes: [vps.count, sps.count, pps.count], nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)`.
  - For H.264, call `CMVideoFormatDescriptionCreateFromH264ParameterSets(..., parameterSetCount: 2, ..., nalUnitHeaderLength: 4, ...)`.
  - Compare `(VPS, SPS, PPS)` byte arrays on every IDR/parameter-set packet; if changed (e.g., Sub ↔ Main switch or camera resolution change), rebuild `CMVideoFormatDescription` and recreate `VTDecompressionSession` (or emit a new `CMSampleBuffer` with the updated format description to `AVSampleBufferDisplayLayer`).

### 5.3 `AVSampleBufferDisplayLayer` Flush & Error Recovery
- **Pitfall:** `AVSampleBufferDisplayLayer` transitions to `.failed` (`error` non-nil) whenever the app moves to the background while frames are still enqueued, when an invalid/corrupted `CMSampleBuffer` is submitted, or when the device locks. Once `.failed`, **all subsequent `enqueue(_:)` calls are ignored forever** until explicitly flushed.
- **Fix:**
  - Observe `Notification.Name.AVSampleBufferDisplayLayerFailedToDecode` and check `layer.status == .failed` before every enqueue.
  - On failure or `UIApplication.willEnterForegroundNotification`: call `layer.flushAndRemoveImage()` (or `layer.sampleBufferRenderer.flush(removingDisplayedImage: true)` on iOS 17+), reset the `CMTimebase` / `AVSampleBufferRenderSynchronizer`, set `waitingForIDR = true`, and drop P/B-frames until the next IDR keyframe arrives.
  - Guard all `enqueue` calls against `UIApplication.shared.applicationState == .background` unless PiP is actively running.

### 5.4 Local Network & Multicast Entitlements
- **Pitfall:** Starting iOS 14+, accessing `192.168.x.x` / `10.x.x.x` triggers a one-time OS Local Network consent prompt; if `NSLocalNetworkUsageDescription` or `NSBonjourServices` is missing, connections silently fail with `POSIXError.EHOSTUNREACH` / `ENETDOWN`. Worse, **UDP Multicast** (`239.255.255.250:3702` ONVIF WS-Discovery and RTSP Multicast) fails with `EPERM` even when Local Network permission is granted unless the app carries the restricted entitlement.
- **Fix:**
  - Include `NSLocalNetworkUsageDescription` and `NSBonjourServices` (`_rtsp._tcp`, `_onvif._tcp`, `_http._tcp`, `_https._tcp`, `_ipcams._tcp`) in `App/Info.plist`.
  - Include `NSAppTransportSecurity` → `NSAllowsLocalNetworking = true` so local HTTP/MJPEG cameras and LAN QR HTTP transfer work without ATS blocks.
  - Request Apple's **`com.apple.developer.networking.multicast`** entitlement in the Apple Developer Portal for App Store / TestFlight builds, and implement a unicast subnet-sweep fallback in `IPCamsNetwork` for Simulator / unentitled development builds.

### 5.5 iOS Background Execution & Picture-in-Picture (PiP) Rules
- **Pitfall:** Unlike Android's `:Background` Foreground Service, iOS suspends the process ~5–30 seconds after entering background; attempting Metal/VideoToolbox GPU work in the background causes immediate `SIGKILL` (`0x8badf00d` / GPU background termination).
- **Fix:**
  - Declare `UIBackgroundModes: ["audio"]` in `App/Info.plist` for continuous baby-monitor audio (`AVAudioSession` `.playback`). Stop submitting video frames to `AVSampleBufferDisplayLayer` and `VTDecompressionSession` upon `didEnterBackground` unless PiP is active.
  - For **PiP**, initialize `AVPictureInPictureController` with `AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: delegate)` and maintain an active `.playback` `AVAudioSession` (use a silent `AVAudioEngine` node only when the camera stream has no audio track and PiP is explicitly active).
  - For **Background Uploads & Quota Cleanup**, use `URLSessionConfiguration.background(withIdentifier:)` and `BGTaskScheduler` (`BGProcessingTaskRequest`).

### 5.6 Memory Ceiling (Jetsam) & Thermal Throttling on 25-Camera Grids
- **Pitfall:** Decoding 16–25 concurrent 1080p/4K streams into uncompressed `BGRA` buffers (`~8 MB` per 1080p frame × 3 buffers × 25 cams = `600+ MB`) triggers iOS Jetsam termination.
- **Fix:**
  - Never allocate `UIImage` / `CGImage` / `Data` inside the decode loop.
  - Use Tier 1 `AVSampleBufferDisplayLayer` for all passive grid tiles; only spin up Tier 2 `VTDecompressionSession` (`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange` — half the bandwidth of BGRA) for cameras with active Motion Detection, AI, or Snapshot export.
  - Monitor `ProcessInfo.processInfo.thermalState` and `os_proc_available_memory()`; automatically drop grid sub-streams to I-frame-only or cap decode FPS under `.serious`/`.critical` thermal states.

### 5.7 Audio Session Interruptions & 2-Way Push-to-Talk AEC
- **Pitfall:** Playing camera audio while capturing microphone input without hardware AEC causes piercing feedback loops.
- **Fix:**
  - Configure `AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])` when Push-to-Talk starts, enabling Apple's hardware Acoustic Echo Canceller, and restore `.playback` when released.
  - Observe `AVAudioSession.interruptionNotification` (phone calls, Siri) to pause/resume audio engines cleanly.

---

## 6. macOS & Xcode Build Guide

### Prerequisites
- **macOS 15 (Sequoia)** or **macOS 14 (Sonoma)**
- **Xcode 16.0+** (or Xcode 15.4+) with iOS 17+ Simulator SDK installed
- **XcodeGen** (`brew install xcodegen`)

### 6.1 Generate & Build the iOS App via XcodeGen
```bash
# 1. Install XcodeGen (one-time)
brew install xcodegen

# 2. Generate IPCams.xcodeproj from project.yml
xcodegen generate

# 3. Open in Xcode
open IPCams.xcodeproj

# 4. Or build from CLI for iOS Simulator
xcodebuild build \
  -project IPCams.xcodeproj \
  -scheme IPCams \
  -destination 'generic/platform=iOS Simulator' \
  -configuration Debug \
  CODE_SIGNING_ALLOWED=NO
```

### 6.2 Build & Test SwiftPM Packages
Each package in `Package.swift` (`IPCamsCore`, `IPCamsNetwork`, `IPCamsMedia`, `IPCamsAnalytics`) can also be tested directly:

```bash
# Run package unit tests on macOS (for platform-independent targets)
swift test

# Or run tests against an available iOS Simulator using xcodebuild
xcodebuild test \
  -scheme IPCamsCore \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  CODE_SIGNING_ALLOWED=NO
```

### 6.3 Running on a Physical iPhone / iPad
1. Open `IPCams.xcodeproj` in Xcode.
2. Select the `IPCams` target → **Signing & Capabilities** → select your Apple Developer **Team**.
3. Ensure the bundle identifier `com.ipcams.ios` (or your personal team override) is provisioned.
4. For ONVIF WS-Discovery multicast on real hardware, add the **Multicast Networking** capability (`com.apple.developer.networking.multicast`, requires Apple portal approval for distribution). Unicast IP range scanning and direct RTSP/ONVIF URLs work immediately with a standard free or paid developer profile.
