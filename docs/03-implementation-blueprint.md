# 03. Bản thiết kế & Lộ trình Triển khai App Mới (Implementation Blueprint)

Tài liệu chuyển hóa toàn bộ nghiên cứu ở [01-product-business-flows.md](01-product-business-flows.md) và [02-technical-architecture.md](02-technical-architecture.md) thành kiến trúc khởi tạo cho ứng dụng **IPCams Android** mới.

---

## 1. Tech Stack Đề xuất

| Tầng | Lựa chọn đề xuất | Lý do |
| :--- | :--- | :--- |
| **Ngôn ngữ & UI** | **Kotlin + Jetpack Compose (Material 3)** + `AndroidView` cho `SurfaceView` | UI hiện đại, mượt, dễ thiết kế đẹp gọn giống `ipcams.app` + hỗ trợ Compose for TV (`androidx.tv:tv-material`). |
| **Lưu trữ cấu hình** | **Room DB** + **EncryptedSharedPreferences / Android Keystore** | Lưu danh sách camera, dashboard/tag, lịch sử sự kiện; mã hóa mật khẩu camera & token an toàn. |
| **Streaming RTSP (Nhanh)** | **Pure-Kotlin RTSP/RTP Client** (TCP interleaved + UDP + Multicast) | Mở luồng gần như tức thời, kiểm soát trực tiếp NAL units H.264/H.265/AV1, nhận track `application/vnd.onvif.metadata`. |
| **Streaming Fallback & Codec** | **Native C++ JNI (`libcore_ffmpeg.so`)** static-link FFmpeg + `-fvisibility=hidden` | Dự phòng cho codec/camera lạ, xử lý RTSP/HLS/DASH khó tính và Software decode + `libswscale` NEON. |
| **Giải mã Video** | **3-Tier Decoder:** `MediaCodec` Direct Surface → `MediaCodec` ByteBuffer + `swscale` → FFmpeg SW | Đạt hiệu năng tối đa trên lưới nhiều camera (Surface), vẫn hỗ trợ Motion/AI/Timestamp (Bitmap) và tự fallback sau 8 giây nếu phần cứng lỗi. |
| **Replay & Ghi MP4** | **AndroidX Media3 (`ExoPlayer` + `Media3 Muxer`)** | Ghi MP4 passthrough không re-encode (H.264/H.265), phát lại thống nhất cho Local + ONVIF Profile G + Cloud qua Adapter Pattern. |
| **Khám phá LAN & ONVIF** | **UDP Multicast WS-Discovery (`239.255.255.250:3702`)** + SOAP ONVIF Profile S/G/T | Tự tìm camera trong mạng nội bộ không cần gõ IP/URL RTSP thủ công. |
| **AI On-device** | **Google AI Edge LiteRT** + Play AI Delivery | Chạy Person/Pet/Vehicle trên NPU/GPU, không phình kích thước APK gốc. |
| **Chạy nền & Tác vụ** | **Foreground Service (`mediaPlayback`)** + **WorkManager** | Ghi hình/cảnh báo nền ổn định, upload đa đích có retry và quản lý quota. |

---

## 2. Cấu trúc Module Đề xuất (Clean Multi-Module Android Project)

```text
IPCams/
├── app/                          # Entry point (Mobile + Tablet + Android TV), DI, Navigation
├── core/
│   ├── model/                    # CameraConfig, Dashboard, VideoCodecContext, EventItem
│   ├── database/                 # Room DB + Encrypted credential store + Export/Import JSON
│   ├── network/                  # OkHttp, Digest Auth, TLS/Self-signed policy, LAN Scanner, ONVIF SOAP
│   └── crypto/                   # AES-GCM + Random Nonce + Endpoint AAD cho LAN QR Transfer
├── media/
│   ├── rtsp-client/              # Pure-Kotlin RTSP/RTP/SDP parser (H.264, H.265, AV1, AAC, Opus, G.711, ONVIF meta)
│   ├── native-ffmpeg/            # CMake + static FFmpeg JNI (ProtocolNative, VideoCodecNative, ColorConverterNative, AudioCodecNative)
│   ├── decoder/                  # Zero-GC FramePool + 3-Tier Decoder (Surface / HW-Bitmap / SW) + 8s fallback watchdog
│   ├── recorder/                 # Passthrough Media3 MP4 Muxer + Pre-recording ring buffer + Quota cleaner + Multi-dest Uploader
│   └── replay/                   # Media3 ExoPlayer + ReplayMediaSourceAdapter (Local, ONVIF Profile G, ...)
├── analytics/
│   ├── motion/                   # 16x9 Grid Motion Detector (3s warmup + 2 Hz + 2-frame debounce + ROI Rect)
│   └── ai-litert/                # Google AI Edge LiteRT wrapper (Person / Pet / Vehicle / Face)
├── feature/
│   ├── liveview/                 # Multi-camera grid (1..25), Zoomable SurfaceView, PTZ overlay, Snapshot, PiP
│   ├── cameras/                  # Manage Cameras, Add Camera Wizard, ONVIF Discovery, Vendor DB (JSON/XML)
│   ├── events/                   # Unified Events List & Timeline Viewer
│   ├── transfer/                 # LAN Encrypted QR Export / Import
│   └── settings/                 # App settings, Passcode/Biometric, Home/Away network rules
└── docs/                         # Tài liệu nghiên cứu & thiết kế
```

---

## 3. Lộ trình Xây dựng theo từng Giai đoạn (Roadmap)

### Giai đoạn 1 — MVP "Sạch & Nhanh như IPCams" (Tuần 1–3)
Mục tiêu: Mở app, tự quét camera LAN/ONVIF hoặc dán link RTSP/MJPEG, xem đa camera siêu mượt không quảng cáo.
- [ ] **Core Model & DB:** `CameraConfig` (Home/Remote host, Main/Sub URL, Digest Auth, TLS policy), `Dashboard` (Tag + Layout).
- [ ] **Discovery & Onboarding:** Quét ONVIF WS-Discovery + SOAP `GetProfiles`/`GetStreamUri` + nhập Generic URL (`rtsp://`, `http://`, `.m3u8`).
- [ ] **Streaming & Decode lõi:**
  - Pure-Kotlin `RtspClient` (TCP/UDP) + Zero-GC `FramePool` (`FreeDeque` ↔ `ReadyDeque` + Drop-until-IDR).
  - Tầng 1 **Direct Surface `MediaCodec`** (H.264 `csd-0/csd-1`, H.265 ghép `VPS+SPS+PPS` vào `csd-0`, xử lý `Canvas ↔ MediaCodec` Surface recreation, zoom `8×`).
- [ ] **Live View UI (Material 3 Dark Mode):** Lưới `1`, `2`, `2×2`, `3×3`, `4×4`, auto-switch Sub/Main stream, chấm xanh/đỏ độ trễ frame, Snapshot, Export/Import file `.ipcams` (JSON).

### Giai đoạn 2 — Độ bền & Tính năng thực chiến (Tuần 4–6)
Mục tiêu: Chạy ổn định trên mọi dòng máy Android giá rẻ & mọi loại camera cũ/mới.
- [ ] **Native `libcore_ffmpeg.so`:** Static-link FFmpeg (`-fvisibility=hidden`) cho FFmpeg RTSP fallback + Tầng 3 SW FFmpeg (`RGB_565` pool + 64-byte padding) + `libswscale` cho Tầng 2 HW→Bitmap.
- [ ] **Watchdog tự phục hồi:** Watchdog 8 giây tự chuyển HW → SW; watchdog 30 giây tự restart codec; tự khởi tạo lại khi đổi SPS/PPS/độ phân giải.
- [ ] **PTZ & Audio:** Điều khiển PTZ chuẩn ONVIF Profile S (Pan/Tilt/Zoom/Presets) + 1-way Audio (AAC/Opus/G.711) + 2-way Audio Push-to-Talk.
- [ ] **LAN QR Transfer:** Chuyển toàn bộ cấu hình camera giữa 2 máy qua HTTP nội bộ mã hóa AES-GCM + 12-byte nonce + Endpoint AAD.
- [ ] **PiP, Floating Window & Android TV:** Hỗ trợ PiP, tối đa 4 cửa sổ nổi chia sẻ cùng Camera Session Controller và giao diện Android TV Leanback.

### Giai đoạn 3 — Ghi hình, AI & Nâng cao (Tuần 7–10)
Mục tiêu: Cạnh tranh trực tiếp với tính năng PRO của tinyCam.
- [ ] **Passthrough MP4 Recording:** Ghi thẳng NAL H.264/H.265 qua Media3 Muxer (0% CPU re-encode) + quản lý Quota tự xóa clip cũ (giữ clip đã Pin).
- [ ] **Motion Detection 4 lớp + AI LiteRT:** Warmup 3s → 2 Hz → 2-frame debounce → xuất ROI `Rect` sang Google AI Edge LiteRT (Person/Pet/Vehicle) chạy GPU/NPU.
- [ ] **Events & Replay:** Trung tâm sự kiện (List + Timeline), bộ lọc theo đối tượng, hỗ trợ **ONVIF Profile G** xem lại thẻ nhớ camera qua Media3 Adapter.
- [ ] **Cảnh báo & Upload đa đích:** Fan-out worker tách luồng (Local / Google Drive / FTP-FTPS / Telegram Bot / Webhook HTTP) đếm tham chiếu bằng `AtomicInteger`.
- [ ] **Background Mode & Built-in Server (tùy chọn PRO):** Foreground Service chạy nền + Pre-recording ring buffer + Web/RTSP re-stream server tích hợp Home Assistant.

---

## 4. Checklist 8 "Bẫy" Kỹ thuật Android cần tránh ngay từ ngày đầu

1. **H.265 `MediaFormat`:** Không nạp riêng `csd-0`/`csd-1`/`csd-2` — Android yêu cầu nối `[VPS + SPS + PPS]` thành 1 `ByteBuffer` duy nhất ở `csd-0`.
2. **SurfaceFlinger BufferQueue:** Không bao giờ dùng chung 1 `Surface` cho cả `Canvas.lockCanvas()` (MJPEG) và `MediaCodec`; bắt buộc recreate `SurfaceView` khi chuyển định dạng.
3. **MediaCodec Deadlock:** Luôn drain output non-blocking (`timeout = 0`) trước khi `dequeueInputBuffer`, và không giữ lock UI thread khi gọi `mediaCodec.stop()/release()`.
4. **GC Stutter khi mở 9–25 camera:** Cấm `new byte[]` hoặc `Bitmap.createBitmap()` trong vòng lặp frame — bắt buộc dùng Object Pool (`ArrayDeque`) và `Bitmap.Config.RGB_565` tái sử dụng.
5. **FFmpeg SIMD Overread:** Mọi `DirectByteBuffer` nạp NAL vào FFmpeg phải dư thêm `64 bytes` padding cuối (`AV_INPUT_BUFFER_PADDING_SIZE`).
6. **Latency Drift trên RTSP:** Khi decoder chậm hơn mạng, phải flush hàng đợi và **bỏ qua toàn bộ P-frame cho đến IDR keyframe tiếp theo** thay vì cố giải mã đuổi kịp.
7. **Android 17+ Local Network:** Xin và kiểm tra quyền `android.permission.ACCESS_LOCAL_NETWORK` trước khi quét LAN / kết nối IP nội bộ / LAN QR transfer.
8. **Chống giật UI trên lưới 25 ô:** Dùng Compose lazy rendering hoặc `<ViewStub>` cho toàn bộ thanh công cụ/PTZ overlay; chỉ khởi tạo khi người dùng chọn ô camera đó.
