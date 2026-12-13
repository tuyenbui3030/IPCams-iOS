# 02. Nghiên cứu Kiến trúc & Kỹ thuật Cốt lõi (Technical Deep Dive)

Tài liệu ghi lại toàn bộ các kỹ thuật thiết kế hệ thống thực chiến được rút ra từ quá trình phân tích tĩnh `tinyCam Monitor` (`com.alexvas.dvr` v20.2.1 + `config.arm64_v8a.apk`) bằng REA.

> **Ghi chú ký hiệu:** Các tên class ngắn như `rq3`, `pi8`, `li8`, `si8`, `ui8`, `ek6`, `jk6`, `bt3`, `d55`, `em5` là tên sau khi R8 obfuscate trong bản phát hành; các tên class không bị obfuscate (`ProtocolNative`, `VideoCodecNative`, `AdvancedSurfaceView`, `RecordingService`, `OverlayService`, `OnvifReplayMediaSourceHandler`...) là tên gốc.

---

## 1. Kiến trúc luồng dữ liệu Video/Audio End-to-End

Để xem mượt đồng thời tới **25 camera HD/4K** trên điện thoại hoặc Android TV cấu hình thấp, luồng dữ liệu được tách thành 5 tầng độc lập, giao tiếp bằng buffer tái sử dụng (zero-GC) và chuyển hướng linh hoạt giữa GPU Surface và CPU Bitmap:

```mermaid
flowchart LR
    subgraph Transport["1. Lớp Giao thức & Thu thập (Network / SDK)"]
        P1["FFmpeg JNI\nProtocolNative + p76"]
        P2["Pure-Kotlin RtspClient\n(kx6/ex6/dx6 SDP)"]
        P3["P2P & Cloud SDKs\nTUTK / HiChip / IoTVideo /\nWebRTC / Agora / Ivy"]
        P4["HTTP / MJPEG / ONVIF\n(vendors.xml 330 hãng)"]
    end

    subgraph Core["2. Lõi điều phối mỗi Camera (rq3 Thread)"]
        Q["Zero-GC Ring Pool\nI0 (Free) ↔ G0 (Ready)\n+ Power-safe I-frame gate"]
        R["Bộ định tuyến Frame\nrq3.i()"]
    end

    subgraph Decode["3. Bộ giải mã 3 tầng (wnb / ri8)"]
        D1["Tầng 1: Direct Surface\nAdvancedSurfaceView + si8/ti8\n(Zero-copy GPU, tối ưu TV)"]
        D2["Tầng 2: HW → Bitmap\nli8 (MediaCodec ByteBuffer)\n+ ColorConverterNative"]
        D3["Tầng 3: SW FFmpeg\npi8 (VideoCodecNative)\n+ RGB_565 Bitmap Pool"]
    end

    subgraph Analytics["4. Phân tích & Ghi hình nhánh phụ"]
        MD["In-App Motion (bt3)\n2 Hz + Warmup 3s +\n2-frame debounce"]
        AI["On-Device AI (d55)\nGoogle AI Edge LiteRT\n(CPU/GPU/NPU + ROI Rect)"]
        REC["MP4 Muxer (ek6/dk6)\nPassthrough NAL hoặc Re-encode\n→ jk6 Fan-out 3 Upload Workers"]
    end

    subgraph UI["5. Hiển thị"]
        V1["AdvancedSurfaceView\n(trong ZoomLayout 8x)"]
        V2["AdvancedImageView\n(Bitmap Canvas + ViewStub)"]
        V3["OverlayService\n(Tối đa 4 cửa sổ nổi)"]
    end

    P1 & P2 & P3 & P4 -->|"rq3.v() NAL bytes + PTS"| Q
    Q --> R
    R -->|"Không cần pixel CPU"| D1 --> V1
    R -->|"Cần MD / AI / Zoom / Fallback"| D2 & D3
    D2 -->|"Lỗi format / 8s timeout"| D3
    D2 & D3 --> V2
    V1 & V2 -.-> V3
    D2 & D3 -->|"Bitmap RGB_565"| MD -->|"Motion ROI Rect"| AI
    R -->|"Raw H.264/H.265 NAL\n(Zero re-encode)"| REC
    D2 & D3 -->|"Bitmap (khi bật Timestamp/MJPEG)"| REC
```

---

## 2. Kiến trúc Native `.so` — Cách tránh xung đột symbol giữa nhiều SDK

Trong `config.arm64_v8a.apk` có `44` file `.so` (~81 MB). Kỹ thuật cốt lõi giúp nhiều bản FFmpeg/OpenSSL từ các SDK camera khác nhau không đụng symbol khi nạp vào cùng 1 process:

- **Static-link + Ẩn visibility (`-fvisibility=hidden`) cho lõi FFmpeg riêng (`libffmpeg.so`, `5.5 MB`):**
  - Toàn bộ `libavcodec`, `libavformat`, `libswscale`, `libswresample`, `libavutil` của app được compile tĩnh vào duy nhất 1 file `libffmpeg.so`.
  - Chỉ export đúng **29 hàm JNI** cho 4 lớp:
    1. `ProtocolNative`: `init`, `connect`, `getSdp`, `getFrame`, `interrupt`, `disconnect`, `destroy`, `getLastError`
    2. `VideoCodecNative`: `initCodec`, `consumeNalUnitsFromDirectBuffer2`, `isFrameReady`, `decodeFrameToDirectBuffer`, `getWidth`, `getHeight`, `getOutputByteSize`, `closeCodec`
    3. `ColorConverterNative`: `initConverter`, `colorConvert`, `getFromColor`, `getToColor`, `closeConverter`
    4. `AudioCodecNative`: `initCodec`, `decodeAudio`, `closeCodec`, `initResampler`, `resample`, `closeResampler`
  - `DT_NEEDED` chỉ phụ thuộc 4 thư viện hệ thống tối thiểu (`libz.so`, `libc.so`, `libm.so`, `libdl.so`).
- **Tách biệt hoàn toàn với các SDK bên thứ ba:**
  - Tencent IoTVideo / Gwell (`libiotvideo.so`, `libvideo_dec.so` [wz265], `libav*.so`, `libssl.1.1.so`)
  - Agora RTC (`libagora-rtc-sdk.so`, `libagora-ffmpeg.so`)
  - WebRTC (`libjingle_peerconnection_so.so`)
  - TUTK/Kalay (`libTUTKGlobalAPIs.so`, `libIOTCAPIs.so`, `libAVAPIs.so`, `libRDTAPIs.so`)
  - Foscam/Ivy + OpenAL AEC (`libIvyIoSdkJni.so`, `libopenal.so`, `libopenal_aec.so` chứa `WebRtc_DelayEstimator*`)
  - HiChip/PPPP/Xiaomi (`libHiChipP2P.so`, `libPPPP_API.so`, `libmi_decoder.so`)
  - AI Runtime (`libLiteRt.so`, `liblitert_jni.so`)

---

## 3. Dual RTSP Engine (`ProtocolNative` vs Pure-Kotlin `RtspClient`)

App duy trì 2 engine RTSP song song cho hai bài toán đối nghịch (tương thích tối đa vs tốc độ mở hình tức thời):

1. **FFmpeg `ProtocolNative` (`p76` + `libffmpeg.so`):**
   - Dùng cho các camera có luồng RTSP/codec âm thanh lạ.
   - Bật các tùy chọn giảm độ trễ của FFmpeg: `rtsp_transport` (`tcp`/`udp`/`udp_multicast`), `fflags=nobuffer`, `max_delay`, `analyzeduration`, `probesize`.
   - Khi dùng UDP Multicast, tự xin `WifiManager.MulticastLock` (`p76.b()`).
   - Đọc packet bằng **DirectByteBuffer** (`ProtocolNative.getFrame(ByteBuffer, AtomicInteger, AtomicLong)`) để hạn chế copy qua ranh giới JNI.
2. **Pure-Kotlin `RtspClient` (`kx6` Video / `ex6` Audio / `dx6` Application):**
   - Bỏ qua bước probe nặng của FFmpeg; tự phân tích SDP và chỉ `SETUP` các track thực sự cần và hỗ trợ:
     - Video: `H.264`, `H.265`, `AV1`
     - Audio: `AAC`, `Opus`, `G.711 uLaw`, `G.711 aLaw`
     - Application: track RTP metadata (`application/vnd.onvif.metadata`) để nhận trực tiếp sự kiện chuyển động/phân tích từ camera ONVIF.
   - Cho thời gian lên hình gần như tức thời.

---

## 4. Producer–Consumer Zero-GC Ring Pool & Backpressure (`rq3.v`, `rq3.k`, `rq3.run`)

Mỗi camera chạy 1 thread xử lý riêng (`rq3 implements Runnable`):

1. **Hồ tái sử dụng đối tượng 2 hàng đợi (`ArrayDeque<mq3>`):**
   - `I0` (khóa `J0`): chứa các gói `mq3` rảnh rỗi.
   - `G0` (khóa `H0`): chứa các gói `mq3` đã nạp NAL bytes chờ giải mã.
   - Producer (`rq3.v`) lấy `mq3` từ `I0.pollFirst()`, chỉ mở rộng mảng `byte[]` (`kg0`) khi gói mới lớn hơn kích thước cũ, `System.arraycopy` dữ liệu vào rồi đẩy sang `G0.addLast()` + `H0.notify()`.
2. **Co giãn kích thước Pool động (`rq3.k`):**
   - Khi trả `mq3` về `I0`, hỏi decoder hiện tại kích thước pool mục tiêu (`wnb.D(mode)`): nếu thiếu thì cấp phát thêm, nếu dư thì bỏ không trả về `I0` để GC thu hồi dần.
3. **Power-Safe Mode (3 dòng code):**
   - Khi bật chế độ tiết kiệm pin (`AppSettings.Z`), producer loại bỏ toàn bộ P-frame (`if (!isKeyFrame) return;`), chỉ giải mã I-frame (1–2 giây/lần) giúp giảm mạnh CPU & pin.
4. **Triệt tiêu độ trễ tích lũy (GOP Flush):**
   - Khi một I-frame mới đến mà hàng đợi đang còn khung hình cũ chưa kịp giải mã (`if (isKeyFrame && decoder.isReady()) flushQueue()`), xả bỏ ngay khung cũ để luôn bám sát thời gian thực.
5. **Backpressure Drop-until-Keyframe (`this.e1`):**
   - Nếu `I0` cạn (decoder chạy chậm hơn mạng), đặt `e1 = true` và bỏ qua toàn bộ P-frame tiếp theo cho đến khi gặp IDR keyframe mới — tránh vỡ khối/nhòe xanh.
6. **Chống sập tiến trình khi thiếu RAM (`rq3.run`):**
   - Bắt riêng `OutOfMemoryError` trong vòng lặp từng camera để hiển thị cảnh báo thay vì làm crash toàn bộ app khi người dùng mở quá nhiều luồng 4K.

---

## 5. Bộ Giải mã Video 3 Tầng & Các "Bẫy" Thực chiến trên Android

### Tầng 1 — Direct Surface MediaCodec (`AdvancedSurfaceView` + `ri8` / `si8` / `ui8` / `ti8`)
- **Zero-copy GPU:** Gắn `MediaCodec` trực tiếp vào `SurfaceView.getHolder().getSurface()`; hỗ trợ `H.264 (1)`, `H.265 (7)`, `AV1 (9)` qua `si8`, và `JPEG (0)` qua `ti8` (`Canvas`). Bọc trong `ZoomLayout` (`maxZoom=8.0`).
- **Chuẩn hóa CSD (`si8.h0`):**
  - `AV1`: không truyền CSD.
  - `H.264`: truyền riêng `csd-0 = SPS`, `csd-1 = PPS`.
  - `H.265`: **ghép `[VPS + SPS + PPS]` thành 1 `ByteBuffer` duy nhất trong `csd-0`**.
- **Epoch & Generation Guard (`AdvancedSurfaceView.c`, `e`):**
  - So sánh byte-array `[VPS, SPS, PPS]` và `(width, height, codecType)` trên mỗi gói tin để tự khởi tạo lại `MediaCodec` khi camera đổi cấu hình giữa chừng (ví dụ đổi Sub ↔ Main stream).
  - Kiểm tra `streamEpoch` để loại bỏ gói tin cũ sau reconnect; đồng bộ `this.R0` + `notifyAll()` để `surfaceDestroyed` không gây crash `MediaCodec IllegalStateException`.
  - **Keyframe Gate (`K(...)`):** Chỉ cấp phát và khởi động `MediaCodec` mới khi đúng gói đầu tiên là I-frame.
- **Bẫy Android "Surface đã bị khóa bởi Canvas" (`this.O0`):**
  - Trên Android, một `Surface` đã từng bị CPU `Canvas.lockCanvas()` chạm vào (khi chạy MJPEG `ti8`) sẽ không cho `MediaCodec` gắn BufferQueue nữa. App giữ cờ `O0`; nếu đổi từ JPEG sang H.264/H.265/AV1, nó tự recreate `SurfaceView` mới (`"Recreating surface used by canvas"`).
- **Chống deadlock & giữ độ trễ thấp trong vòng `MediaCodec` (`ui8.g0`):**
  - Luôn xả output không chặn (`drainOutput(0)`) **trước** khi gọi `dequeueInputBuffer(20ms)` (lặp tối đa `500ms` có kiểm tra cờ hủy).
  - Nếu hết input buffer hoặc gói lớn hơn buffer, đặt cờ `this.n = true` bỏ qua mọi P-frame tới khi có keyframe kế tiếp.
  - Ngay sau `queueInputBuffer`, xả output ngay (`timeout = 10ms`).

### Tầng 2 — Hardware MediaCodec ByteBuffer → Bitmap (`li8` + `ColorConverterNative`)
- Dùng khi cần vừa tận dụng giải mã phần cứng vừa có `Bitmap` trên CPU (cho Motion Detection, AI Object Detection, Auto Zoom Track, Timestamp burn-in).
- **Bảng ánh xạ YUV đặc thù SoC (`li8.f0`):** Hỗ trợ đồng thời chuẩn Android (`19`, `21`, `25`, `27`) và mã màu riêng của Qualcomm/TI (`2130706688`, `2141391872`, `2141391875`, `2141391876`).
- Chuyển đổi màu qua JNI `ColorConverterNative` (`libswscale` NEON) vào `DirectByteBuffer` tái sử dụng → `copyPixelsFromBuffer` vào `Bitmap.Config.RGB_565` tái sử dụng.
- **Watchdog 8 giây tự Fallback sang Software (`rq3.i`):** Nếu `MediaCodec` gặp màu lạ (`DecoderFatalException`) **hoặc sau 8 giây đầu nhận gói mà không giải mã được khung hình nào**, app tự bật `s1 = true` và chuyển mượt sang Tầng 3 (`pi8`).

### Tầng 3 — Software FFmpeg Decoder (`pi8` + `VideoCodecNative`)
- **Đệm 64 byte (`AV_INPUT_BUFFER_PADDING_SIZE`):** Luôn cấp phát `DirectByteBuffer(len + 64)` và ghi 64 byte đệm cuối cho bộ đọc SIMD của FFmpeg.
- **Tiết kiệm 50% RAM với `Bitmap.Config.RGB_565`:** Camera không cần kênh Alpha; tái sử dụng 1 đối tượng `Bitmap` duy nhất cho mỗi luồng.
- **Viewport-Aware Downscaled Decode (`rq3.i`):** Khi ô camera nhỏ trên lưới nhiều ô và chưa zoom, truyền thẳng `displayWidth × displayHeight` vào decoder để giảm kích thước ngay từ tầng giải mã; khi người dùng pinch-zoom mới truyền `(-1, -1)` để giải mã full độ phân giải gốc.
- **Tự phục hồi:** Khi native trả `-2` (đổi độ phân giải) hoặc quá `30 giây` không ra frame mới, tự đóng và khởi tạo lại codec.

---

## 6. Trừu tượng hóa 330 Hãng Camera & Media3 Replay Adapter

1. **Khai báo có kế thừa (`res/xml/vendors.xml`):**
   - Dùng thuộc tính `basedOn="Vendor:Model"` để kế thừa toàn bộ URL và chỉ ghi đè các lệnh khác biệt.
   - Dùng biến mẫu (`%USERNAME%`, `%PASSWORD%`, `%VALUE%`, `%PRESETNO%`, `%CAMERANO%`, `%FRIGATECAMERA%`, `%SYNCAMERAID%`, `%TOKEN%`) và cặp URL Main/Sub (`Snap`/`Snap2`, `Push`/`Push2`, `RTSP`/`RTSP2`).
   - Các giao thức phức tạp (Cloud/P2P/NVR) ánh xạ tới class Java triển khai `ap0` và khởi tạo qua reflection.
2. **Unified Replay Player (`CommandCloudCamera$MediaSourceHandler` + Media3 ExoPlayer):**
   - Toàn bộ nguồn xem lại (ONVIF Profile G, Scrypted WebRTC, Tapo Cloud mã hóa, Eufy, EZVIZ, Yi, Zmodo) đều quy về **1 UI player duy nhất** (`AdvancedExoPlayerView`) bằng cách triển khai `k(Context): MediaSource` trả về `ProgressiveMediaSource` với custom `DataSource.Factory` + `ExtractorsFactory`:
     - `OnvifReplayMediaSourceHandler`: bọc RTSP Replay + tự truyền duration `(endMs - startMs) * 1000` cho thanh tua.
     - `ScryptedReplayMediaSourceHandler`: nối WebRTC stream qua URI ảo `scrypted://<id>/<ts>`.
     - `TapoCloudMediaSourceHandler`: giải mã luồng cloud ngay trong lớp `DataSource` trên OkHttp, phần tách container dùng `DefaultExtractorsFactory` chuẩn của Media3.

---

## 7. Motion Detection 4 lớp (`bt3`) & AI LiteRT (`d55`)

### 7.1. Chống báo động giả trong `bt3.a()`
1. **Warmup 3 giây:** Khi mới mở luồng hoặc sau khoảng trống mạng `> 10s`, không kích hoạt báo động trong 3 giây đầu (tránh false alarm do auto-exposure / IR-cut).
2. **Throttling 2 Hz:** Chỉ chạy so sánh khung hình tối đa mỗi `500ms` (`d > 0.5d`) trên bản thu nhỏ và mặt nạ lưới `16×9` (`CameraSettings.v1` dạng bitmask hex).
3. **2-Frame Debounce:**
   - Khung chuyển động đầu tiên chưa báo động mà lưu đệm (`this.i = bitmapJ`, `"Waiting to repeat"`).
   - Khung chuyển động thứ 2 trong vòng `30 giây` mới bắn sự kiện thật — và gửi kèm **khung đầu tiên** để bắt đúng lúc đối tượng mới xuất hiện. Nếu quá `30s` không lặp lại thì hủy và `recycle()`.
4. **Truyền ROI xuống AI:** Tính bounding-box `Rect` từ lưới ô `boolean[][]` đang chuyển động và chuyển thẳng sang `d55.c(type, bitmap, ts, elapsed, roiRect)`.

### 7.2. AI On-device (Google AI Edge LiteRT)
- Tải model động qua **Play AI Delivery** (`ai-delivery:0.1.1-alpha01`) + **Asset Packs** để giữ APK gọn nhẹ.
- Chạy qua **`libLiteRt.so` / `liblitert_jni.so`**, tự dò bộ tăng tốc phần cứng (`Environment.nativeGetAvailableAccelerators`) với khai báo sẵn các native library NPU/DSP/GPU (Qualcomm CDSP, Pixel EdgeTPU, MediaTek Neuron/APU, OpenCL) trong `AndroidManifest.xml`.

---

## 8. Ghi hình Passthrough (`ek6`), Fan-out Upload (`jk6`) & LAN QR Crypto (`em5`)

### 8.1. Ghi MP4 không mã hóa lại (`ek6.M`)
- **Passthrough (`hk6.Y`):** Nếu codec là H.264/H.265 và không bật nhúng chữ timestamp (`!z`), đẩy thẳng NAL bytes nén vào Media3 MP4 Muxer (`dk6.a().f(...)`) → tốn gần như `0%` CPU mã hóa.
- **Re-encode (`hk6.X`):** Chỉ bật khi nguồn là MJPEG hoặc cần vẽ đè timestamp lên `Bitmap`.
- Tự đóng/mở lại file muxer khi độ phân giải hoặc trạng thái audio (`gk6`) thay đổi giữa chừng.

### 8.2. Upload Đa đích bất đồng bộ có Reference Counting (`RecordingService` + `jk6.a`)
- Mỗi bản ghi `RecEntry` có **bitmask đích 3-bit (`Y`)** và **bộ đếm tham chiếu `AtomicInteger` (`K0`)**.
- Mỗi camera có **3 worker thread độc lập (`kk6[3]`)** (Cloud / FTP / Telegram) để đích mạng chậm không bao giờ chặn luồng ghi Local hay đích khác; file đệm chỉ được giải phóng khi `K0` về `0`.

### 8.3. Chuyển cấu hình qua LAN QR với AEAD (`ExportCameraSettingsActivity` + `em5.a`)
- Tránh hoàn toàn rắc rối chứng chỉ TLS tự ký trên IP nội bộ (`192.168.x.x`) bằng mã hóa tầng ứng dụng trên HTTP nội bộ:
  - QR mang URI `tinycam://pair?v=1&host=...&port=...` kèm khóa phiên tạm.
  - Mỗi request `POST http://<ip>:<port>/v1/<endpoint>` sinh **12-byte random nonce** từ `SecureRandom`, mã hóa **AES-GCM** và gắn tên `<endpoint>` (chiều về là `<endpoint>-response`) làm **AAD** để chống tấn công phát lại chéo endpoint.
  - Gói tin `[sessionId || nonce(12B) || ciphertext+tag]`, tắt redirect (`setInstanceFollowRedirects(false)`) và giới hạn kích thước phản hồi (`<= 4096 bytes`).

### 8.4. Tối ưu UI lưới 25 Camera & Tách Process
- **Lazy `<ViewStub>` (`imagelayout_all_controls.xml`):** Toàn bộ control nặng (nút bấm, bảng thông số, đồ thị audio, joystick PTZ) chỉ được inflate khi người dùng chạm vào camera.
- **Tách Camera Controller (`ut0`) khỏi UI Container (`ImageLayout`):** Dùng chung hoàn toàn giữa `LiveViewActivity`, `TvMainActivity` và `OverlayService` (tối đa 4 cửa sổ nổi `TYPE_APPLICATION_OVERLAY`, lưu tọa độ từng cửa sổ trong `AppSettings`).
- **Tách process nền (`android:process=":Background"`):** Cách ly heap của dịch vụ chạy nền với UI chính.

---

## 9. Ghi chú phạm vi phân tích (FREE vs PRO & các phần phụ chưa bóc sâu)

- **Các module chỉ tồn tại ở bản PRO (`com.alexvas.dvr.pro` — bị stub trong APK bản FREE):** Built-in Web Server (`mp8` rỗng), RTSP Re-stream Server, Background Mode đầy đủ + Pre-recording, Tasker Plugin execution, Google Cast / Wear OS.
- **Các luồng phụ trong bản FREE mới chỉ phân tích ở mức tổng quan (có thể đào sâu thêm khi cần triển khai):** Network Scanner (WS-Discovery ONVIF), 2-Way Audio + AEC pipeline (`AudioCodecNative`, `libopenal_aec.so`), UPnP Port Mapper, chi tiết giao thức proprietary từng hãng Cloud/P2P (Tapo 8800, Reolink 9000, Wyze, Nest SDM...), Widget Worker và RTMP Live Streaming.
