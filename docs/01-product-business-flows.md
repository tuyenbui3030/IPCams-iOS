# 01. Danh mục Nghiệp vụ Sản phẩm (Product & Business Flows)

Tài liệu tổng hợp toàn bộ nghiệp vụ tham chiếu từ hai ứng dụng hàng đầu:
- **`IPCams` (`ipcams.app`, Nogosoft LLC — chỉ có trên hệ sinh thái Apple):** mạnh về UX hiện đại, gọn nhẹ, dashboard nhiều camera, import/export `.ipcams`, dark mode, privacy-first.
- **`tinyCam Monitor` (`com.alexvas.dvr` v20.2.1 — Android):** mạnh toàn diện nhất trên Android về giao thức, hiệu năng đa luồng, AI on-device, ghi hình, chạy nền và tích hợp Smart Home.

---

## 1. Quản lý & Khám phá Camera (Camera Onboarding & Management)

### 1.1. Các nguồn thêm Camera
1. **Thêm thủ công theo hãng/model (Vendor Database):**
   - Cơ sở dữ liệu tích hợp sẵn `330` hãng & `1,272` model (trong tinyCam `vendors.xml`), định nghĩa trước đường dẫn `Snap`, `Push`, `RTSP` (Main/Sub), lệnh PTZ và điều chỉnh ảnh.
   - Hỗ trợ nạp thêm tệp cấu hình hãng do người dùng tự viết (`custom_vendors.xml`).
2. **Thêm qua URL tổng quát (Generic URL):** Nhập trực tiếp `HTTP`, `HTTPS`, `RTSP`, `RTSPS`, `HLS (.m3u8)`, `DASH (.mpd)`.
3. **Thêm theo chuẩn ONVIF:** Hỗ trợ **ONVIF Profile S** (Live View + PTZ) và **ONVIF Profile G** (Xem lại sự kiện / thẻ nhớ).
4. **Quét mạng LAN (Network Scanner):**
   - Quét theo dải IP (`From`–`To`) và dải port định sẵn / tùy chỉnh (`1–65535`).
   - **Advanced Mode:** chủ động dò giao thức/nhận diện tự động model camera (có hỗ trợ nhập credential admin) và cảnh báo thiết bị có lỗ hổng bảo mật đã biết.
   - Yêu cầu quyền `ACCESS_LOCAL_NETWORK` ("Nearby Devices") trên Android 17+.
5. **Thêm Camera Cloud theo Wizard 3 bước:**
   - Bước 1: Chọn hãng Cloud (Wyze, Tapo, Reolink, EZVIZ, Eufy, Ring, Nest SDM, Tuya, Blink, Arlo, Xiaomi MISS...).
   - Bước 2: Liên kết tài khoản (Username/Password, chọn quốc gia tài khoản với Eufy/Tuya, OAuth SDM với Nest, Captcha với Eufy/Xiaomi, 2FA với Ring/EZVIZ/Wyze).
   - Bước 3: Chọn danh sách camera thuộc tài khoản để thêm hàng loạt.
6. **Thêm NVR / Smart Home Server:**
   - Frigate NVR (HTTP/HTTPS + go2rtc RTSP), Scrypted NVR (WebRTC live + replay), Synology Surveillance Station (DSM 7), Blue Iris (v1–v6), iSpyConnect Agent DVR.
7. **Biến thiết bị Android thành IP Camera:** Dùng camera trước, camera sau hoặc camera USB ngoài (`External`) để phát hình.
8. **Camera mẫu (Demo/Public Webcams):** Cho phép thêm nhanh camera công khai để người dùng trải nghiệm ngay lần đầu mở app.

### 1.2. 10 chế độ giao thức kết nối
1. `Snapshot (JPEG)`
2. `Server push (MJPEG)`
3. `HTTP (H.264 / H.265)`
4. `RTSP over TCP (H.264 / H.265)`
5. `RTSP over UDP (H.264 / H.265)`
6. `RTSP over UDP Multicast (H.264 / H.265)`
7. `Proprietary (H.264 / H.265)` — giao thức LAN riêng từng hãng (Reolink port 9000, Tapo port 8800...)
8. `P2P (H.264 / H.265)` — TUTK/Kalay (UID 20 ký tự), HiChip/CamHi (UID 17 ký tự), PPPP/TNP, Ivy/Foscam, IoTVideo
9. `Cloud` — kết nối qua API/RTC đám mây của hãng
10. `Undefined (Auto-guess)` — tự dò giao thức tối ưu

### 1.3. Cấu hình nâng cao từng Camera
- **Home vs Remote Network:** Tự động chuyển giữa IP nội bộ (khi ở Home Wi-Fi) và tên miền/IP Public (khi dùng 4G/5G hoặc Wi-Fi ngoài).
- **Stream Profile:** Chọn `Auto` (Sub khi xem lưới, Main khi xem toàn màn hình), `Main` hoặc `Sub`.
- **Bảo mật kết nối:** HTTPS/TLS (Modern/Obsolete, cảnh báo chứng chỉ self-signed), HTTP Digest Auth (mã hóa mật khẩu) vs Basic Auth.
- **Tổ chức theo Tag / Dashboard:** Gắn Tag để gom nhóm camera (ví dụ: *Tầng 1*, *Sân vườn*, *Cửa hàng*); mỗi Tag lưu riêng bố cục hiển thị.
- **Trạng thái thiết bị:** Hiển thị chấm trạng thái độ tươi khung hình (`> 3s` đỏ / `<= 3s` xanh), hiển thị `% pin` cho camera dùng pin (làm mới mỗi 30s khi live view), kiểm tra sức khỏe kết nối (bitrate, FPS nhận/hiển thị/rơi).

---

## 2. Xem Trực tiếp (Live View) & Trải nghiệm Đa màn hình

- **Hệ thống bố cục lưới (Multi-camera Layouts):**
  - Đối xứng: `1`, `2`, `2h`, `3`, `2×2`, `2×3`, `3×2`, `3×3`, `2×4`, `2×5`, `3×4`, `3×5`, `3×6`, `4×4`, `5×5` (tối đa **25 camera/trang**).
  - Bất đối xứng (1–3 camera chính lớn + các ô nhỏ xung quanh): `1b4s`, `1b5s`, `1b12s`, `2b8s`, `3b4s`.
- **Tương tác xem hình:**
  - Vuốt chuyển camera/trang, chế độ **Sequence mode** (tự xoay vòng camera theo timeout).
  - Pinch-to-zoom (lên tới `8×`), double-tap zoom, xoay ảnh (`0°/90°/180°/270°`), lật ngang/dọc, giữ tỷ lệ gốc hoặc lấp đầy khung.
  - Chụp nhanh (Snapshot) & chia sẻ ngay; chế độ giữ sáng màn hình / tự làm mờ khi rảnh (`Dim screen on idle`) / khóa hướng màn hình / Dark mode.
- **Điều khiển PTZ & Phần cứng Camera:**
  - Di chuyển 8 hướng, về vị trí Home, Zoom Tele/Wide, Focus (Auto/Manual/Near/Far), Iris (Auto/Manual/Open/Close).
  - Lưu & gọi **Preset 1–8**.
  - Bật/tắt **IR / LED** (`On/Off/Auto`), đóng/ngắt **Relay**, chỉnh thông số hình ảnh (Brightness, Contrast, Hue, Saturation, Sharpness, Exposure, Shutter, Compression, Quality, FrameRate), gửi lệnh tùy biến (Reboot, Privacy Mode).
  - Hỗ trợ điều khiển PTZ bằng **vuốt màn hình**, **tay cầm Bluetooth (Gamepad)** và **cảm biến xoay 3D điện thoại**.
- **Âm thanh 2 chiều & Chạy nền:**
  - Nghe âm thanh 1 chiều kèm khuếch đại (**Amplification**) và lọc ngưỡng im lặng (**Squelch** — chỉ phát tiếng khi âm thanh vượt ngưỡng).
  - Đàm thoại 2 chiều (**Push-to-talk**, khử tiếng vọng AEC, tắt loa ngoài khi bật mic).
  - **Background Audio:** Nghe tiếng camera chạy nền có biểu đồ mức âm thanh trên thanh thông báo (phục vụ trông trẻ / baby monitor).
- **Đa chế độ hiển thị & Nền tảng:**
  - **Picture-in-Picture (PiP)** chuẩn Android.
  - **Floating Windows (`OverlayService`):** Tối đa **4 cửa sổ camera nổi** đè lên ứng dụng khác, kéo thả và thay đổi kích thước tự do.
  - **Android TV / Google TV / Fire TV:** Giao diện Leanback, điều khiển bằng remote, đề xuất kênh vừa xem.
  - **Google Cast** (Chromecast) & **Wear OS** (Smartwatch). *(PRO)*
  - **RTMP Live Streaming:** Đẩy luồng camera trực tiếp lên server RTMP (YouTube Live...).

---

## 3. Phát hiện Thông minh (Motion, Audio & On-Device AI)

- **Phát hiện chuyển động trên ứng dụng (In-App Motion Detection):**
  - Mặt nạ lưới vùng phát hiện `16×9`, tùy chỉnh độ nhạy, vẽ khung chuyển động và thông số debug.
  - **Auto Digital Zoom & Track:** Tự động phóng to và bám theo vùng có chuyển động trên màn hình Live View.
- **Phát hiện chuyển động trên Camera (On-Camera MD):** Đọc sự kiện từ camera/NVR qua ONVIF metadata hoặc HTTP API.
- **Nhận diện đối tượng bằng AI trên thiết bị (On-Device AI):**
  - Phân loại **Người (Person), Thú cưng (Pet), Phương tiện (Vehicle)** và **Khuôn mặt (Face)**.
  - Chế độ chạy: *Liên tục* hoặc *Chỉ kích hoạt khi có In-App Motion* (tiết kiệm pin/CPU).
  - Cho phép chọn phần cứng tăng tốc (CPU / GPU / NPU) và số luồng.
- **Cảnh báo âm thanh (Audio Alarm):** Kích hoạt sự kiện khi mức gain âm thanh vượt ngưỡng.
- **Hành động phản ứng khi phát hiện sự kiện:**
  - Phát âm thanh cảnh báo (14 âm thanh tích hợp sẵn), rung.
  - Đánh thức màn hình và mở Live View camera tương ứng (khi đang chạy nền).
  - Gửi System Notification, **Email (SMTP)**, **Telegram Bot** (tin nhắn + video clip), **Webhook HTTP(S)**.

---

## 4. Ghi hình, Lưu trữ & Xem lại Sự kiện (Recording & Archive)

- **Chế độ ghi hình:**
  - Ghi thủ công hoặc tự động theo sự kiện chuyển động/AI.
  - **Pre-recording** (ghi đệm trước khi xảy ra chuyển động trong Background Mode) & **Post-recording** (ghi thêm sau khi hết chuyển động).
  - Đóng gói MP4 (Media3 Muxer), tùy chọn nhúng timestamp, chỉnh FPS ghi, tự động cắt file theo thời lượng (phút) hoặc dung lượng (MB), hỗ trợ phát nhanh dạng **Time-lapse**.
- **Đích lưu trữ & Quản lý Quota xoay vòng:**
  - **Local Storage** (bộ nhớ trong / thẻ nhớ ngoài).
  - **Cloud cá nhân:** Google Drive, Dropbox, Microsoft OneDrive, ownCloud.
  - **FTP / FTPS** (hỗ trợ TLS).
  - **Telegram Group** (gửi clip qua Bot API).
  - Thiết lập **Quota (MB)** riêng cho từng đích — tự động xóa clip cũ nhất khi đầy (bảo vệ các clip đã **Pin**).
- **Trung tâm Sự kiện & Xem lại (Events & Playback):**
  - Xem tập trung cả sự kiện **Local**, **Cloud của hãng** và **thẻ nhớ SD trên camera** (Wyze, Reolink, Tapo, EZVIZ, ONVIF Profile G, Scrypted).
  - Bộ lọc theo loại sự kiện (`Motion`, `Person`, `Pet`, `Vehicle`, `Face`, `Sound`, `Doorbell`, `Pinned`), theo camera, theo ngày giờ; chuyển đổi giữa **List View** và **Timeline View**.

---

## 5. Chạy nền, Server tích hợp & Tự động hóa

- **Background Mode *(PRO)*:** Chạy trên process riêng (`:Background`) dạng Foreground Service, giám sát liên tục nhiều camera, chạy AI/MD, ghi hình và đồng bộ nền; theo dõi % CPU, tốc độ mạng In/Rec và dung lượng trống.
- **Built-in Web Server *(PRO)*:** Máy chủ web HTTP/HTTPS tích hợp (cổng mặc định `8083`, tự sinh chứng chỉ tự ký lưu trong Android Keystore hoặc nạp chứng chỉ PKCS12, phân quyền `admin`/`guest`, xem tới 25 camera trên trình duyệt kèm âm thanh 1 chiều).
- **Built-in RTSP Re-stream Server *(PRO)*:** Phát lại luồng các camera (kể cả camera Cloud/P2P) ra chuẩn RTSP (H.264/H.265/AV1 + audio pass-through) cho hệ thống bên ngoài như Home Assistant (`ha-tinycam`).
- **Tự khởi động & Watchdog:** Tự chạy Live View / Background Mode / Web Server khi bật máy (`BOOT_COMPLETED`) hoặc sau cập nhật app; tự khởi động lại Live View sau 30 giây nếu bị crash.
- **Tự động hóa & Tích hợp Android:**
  - **Tasker Plugin *(PRO)*:** Nhận action điều khiển app và bắn trigger sự kiện sang Tasker.
  - **Android Quick Controls (`ControlsProviderService`):** Bật/tắt nhanh Background Mode, Web Server và mở nhanh Live View từ bảng Device Controls.
  - **Deep Links:** `tinycam://live/camera`, `tinycam://live/layout`, `tinycam://pair`, và đăng ký mở trực tiếp link `rtsp://` hoặc `http(s)` MJPEG.
  - **Home Screen Widgets:** Widget xem hình camera định kỳ & Widget công tắc bật/tắt nhanh.

---

## 6. Bảo mật, Mạng & Sao lưu / Di chuyển cấu hình

- **Khóa ứng dụng:** Bảo vệ bằng App Passcode (PIN) hoặc Sinh trắc học (vân tay / khuôn mặt / khóa màn hình).
- **UPnP Port Forwarding Mapper:** Tự lấy IP Public, quét router UPnP/IGD để tự động mở port truy cập từ xa.
- **Sao lưu & Đồng bộ danh sách camera:**
  - Export/Import ra bộ nhớ máy hoặc đồng bộ lên Cloud (Google Drive, Dropbox, OneDrive).
  - **Chuyển cấu hình mã hóa qua LAN bằng mã QR (`tinycam://pair`):** Quét QR giữa 2 máy Android để chuyển toàn bộ danh sách camera và token trên mạng Wi-Fi nội bộ.
  - Ghim shortcut từng camera ra màn hình chính (`Pin to home`) hoặc chia sẻ cấu hình qua email.

---

## 7. Mô hình Thương mại hóa (Monetization) đã quan sát

- **tinyCam Monitor không dùng In-App Billing (IAP) trong bản FREE.** Thay vào đó phát hành thành **2 ứng dụng riêng biệt** từ **cùng 1 mã nguồn Gradle** (2 Product Flavors):
  - **Bản FREE (`com.alexvas.dvr`):** Miễn phí, gắn quảng cáo **AdMob + Google UMP**, các tính năng PRO (Web Server, RTSP Server, Background Mode đầy đủ, Tasker, Cast...) bị loại bỏ/stub ngay lúc compile và hiển thị nút chuyển hướng sang trang mua bản PRO trên Store.
  - **Bản PRO (`com.alexvas.dvr.pro`):** Mua đứt 1 lần trên Google Play / Amazon Appstore, sạch quảng cáo, biên dịch đủ toàn bộ module nâng cao.
- **Cân nhắc cho app mới của bạn:**
  - Nếu muốn **trải nghiệm nâng cấp mượt không cần cài 2 app**: dùng **1 app duy nhất + Google Play Billing (One-time Unlock hoặc Subscription)**.
  - Nếu muốn **bảo vệ chặt code tính năng trả phí khỏi việc chỉnh sửa APK miễn phí**: học theo mô hình tách flavor / tách app hoặc tách module động (Dynamic Feature Module).
