# IPCams (Android) — Research & Product Foundation

Thư mục khởi tạo cho dự án ứng dụng xem & quản lý Camera IP trên Android, kết hợp:
- **Triết lý UX/UI của `IPCams` (`ipcams.app` — iOS/macOS):** tối giản, hiện đại, chạy nội bộ ưu tiên quyền riêng tư (local-first), xem nhiều camera dạng dashboard mượt mà.
- **Kỹ thuật lõi thực chiến từ nghiên cứu `tinyCam Monitor` (`com.alexvas.dvr` v20.2.1):** tối ưu hiệu năng đa luồng 25 camera, giải mã 3 tầng (Surface / HW-Bitmap / SW FFmpeg), phát hiện chuyển động chống báo động giả, AI on-device LiteRT, ghi MP4 passthrough không re-encode và truyền cấu hình mã hóa qua LAN QR.

---

## Cấu trúc tài liệu nghiên cứu

| Tài liệu | Nội dung chính |
| :--- | :--- |
| [docs/01-product-business-flows.md](docs/01-product-business-flows.md) | Toàn bộ danh mục nghiệp vụ sản phẩm: quản lý/khám phá camera, 10 nhóm giao thức, live view đa khung hình, PTZ, âm thanh 2 chiều, phát hiện chuyển động/AI, ghi hình/xem lại, chạy nền, tự động hóa, sao lưu và mô hình thương mại hóa (Monetization & Multi-Flavor). |
| [docs/02-technical-architecture.md](docs/02-technical-architecture.md) | Đào sâu kỹ thuật kiến trúc & luồng thực thi: cách đóng gói `.so` tránh xung đột symbol, Dual RTSP Engine, Producer–Consumer Zero-GC Ring Pool, bộ giải mã 3 tầng + xử lý lỗi `MediaCodec` đặc thù Android, Media3 Replay Adapter, Motion Detection 4 lớp, ghi MP4 Passthrough + upload fan-out, và mã hóa AES-GCM qua LAN QR. |
| [docs/03-implementation-blueprint.md](docs/03-implementation-blueprint.md) | Bản thiết kế khởi tạo cho app mới: tech stack đề xuất (Kotlin + Jetpack Compose + Media3 + Native FFmpeg + LiteRT), cấu trúc module, thiết kế data model, và lộ trình xây dựng theo từng giai đoạn (MVP → V1 → V2 Pro). |
| [docs/04-ios-swift-architecture.md](docs/04-ios-swift-architecture.md) | Bản thiết kế kiến trúc **IPCams iOS (iOS 17+, Swift 5.10/6)**: ánh xạ toàn bộ kỹ thuật sang Apple frameworks (`SwiftUI`, `Network.framework`, `VideoToolbox`, `AVSampleBufferDisplayLayer`, `AVAssetWriter` passthrough, `Vision`/`CoreML`, `CryptoKit`, `Keychain`, `LocalAuthentication`, `AVPictureInPictureController`), checklist bẫy kỹ thuật Apple & hướng dẫn build Xcode. |

---

## IPCams iOS (Native Swift 5.10+ / iOS 17+)

Dự án cũng cung cấp nền tảng kiến trúc và cấu hình build cho phiên bản **iOS native** (iPhone & iPad, Bundle ID `com.ipcams.ios`):

- **Tài liệu kiến trúc:** [docs/04-ios-swift-architecture.md](docs/04-ios-swift-architecture.md)
- **Swift Packages (`Package.swift`):** `IPCamsCore`, `IPCamsNetwork`, `IPCamsMedia`, `IPCamsAnalytics` (tương ứng trong `Packages/`).
- **Cấu hình ứng dụng & tài nguyên:** [project.yml](project.yml) (XcodeGen), [App/Info.plist](App/Info.plist), [App/Resources/vendors.json](App/Resources/vendors.json), [App/Resources/Assets.xcassets](App/Resources/Assets.xcassets/Contents.json), và CI workflow [.github/workflows/ios-ci.yml](.github/workflows/ios-ci.yml).

### Ảnh chụp thực tế trên iOS Simulator (Xcode 26.3 / iOS 26)

| Live Dashboard (2×2) | Cameras | Events & Archive | Settings | LAN QR Transfer |
| :---: | :---: | :---: | :---: | :---: |
| ![Live Dashboard](docs/screenshots/01-live-dashboard.png) | ![Cameras](docs/screenshots/02-cameras-list.png) | ![Events](docs/screenshots/03-events-center.png) | ![Settings](docs/screenshots/04-settings.png) | ![LAN QR Transfer](docs/screenshots/05-lan-qr-transfer.png) |

### Các bước build iOS trên macOS

```bash
# 1. Cài đặt XcodeGen (nếu chưa có)
brew install xcodegen

# 2. Sinh file IPCams.xcodeproj từ project.yml
xcodegen generate

# 3. Build trên iOS Simulator (không cần ký chứng chỉ)
xcodebuild build \
  -project IPCams.xcodeproj \
  -scheme IPCams \
  -destination 'generic/platform=iOS Simulator' \
  -configuration Debug \
  CODE_SIGNING_ALLOWED=NO

# 4. Hoặc mở dự án trong Xcode
open IPCams.xcodeproj
```

---

## Tóm tắt định vị sản phẩm mục tiêu

1. **Local-first & Privacy-first:** Không ép người dùng tạo tài khoản đám mây; kết nối trực tiếp tới camera qua **ONVIF, RTSP/RTSPS, MJPEG, HLS/DASH**.
2. **Mở luồng tức thời & nhẹ máy:** Ưu tiên **Pure-Kotlin RTSP Client** + **Direct Surface MediaCodec (zero-copy)** làm mặc định cho Live View đa ô; tự động fallback sang FFmpeg khi gặp SoC/codec lạ.
3. **Sạch, hiện đại, đa thiết bị:** Giao diện Material 3 hỗ trợ điện thoại, máy tính bảng và Android TV / Google TV ngay từ thiết kế ban đầu.
4. **Dễ mở rộng:** Cấu hình camera khai báo theo template XML/JSON có kế thừa (`basedOn`) và kiến trúc Adapter cho từng giao thức / nguồn phát lại.
