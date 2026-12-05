# Báo cáo nghiên cứu tính năng mới, phân tích đối thủ và lộ trình triển khai cho Gaze

- **Ngày lập báo cáo:** 01/12/2026
- **Phiên bản mã nguồn khảo sát:** Gaze `v0.20.0` (commit `7a8bd69`, Swift 6, mục tiêu `macOS 26.0+`)
- **Phạm vi khảo sát:** 12 ứng dụng và nền tảng cùng phân khúc thuộc 5 nhóm chức năng, đối chiếu trực tiếp với kiến trúc 10 module Swift Package của Gaze, các ràng buộc của macOS 26 (Tahoe) và lộ trình hiện hành trong [gaze-handover-roadmap-vi.md](gaze-handover-roadmap-vi.md).

---

## 1. Tóm tắt điều hành

**Gaze** hiện là một trong những ứng dụng mở khóa khuôn mặt mã nguồn mở (MIT) có chiều sâu kỹ thuật và kỷ luật bảo mật cao nhất trên macOS. So với các dự án cùng loại chỉ dừng ở việc nhập mật khẩu màn hình khóa, Gaze `v0.20.0` đã tích hợp hoàn chỉnh chống giả mạo bắt buộc (*fail-closed*), thử thách chuyển động kết hợp theo dõi mống mắt (MediaPipe Iris), khóa khi rời máy, App Lock kèm Finder Extension, duyệt quyền quản trị và `sudo` qua PAM, ảnh cảnh báo kẻ xâm nhập, cùng nhánh thử nghiệm điền mật khẩu / Passkeys.

Tuy nhiên, khảo sát mở rộng 12 sản phẩm đối thủ và rà soát sâu mã nguồn chỉ ra **3 kết luận chiến lược quan trọng nhất** cho giai đoạn phát triển kế tiếp:

1. **Vùng cơ hội khác biệt lớn nhất nằm ở *Chống nhìn trộm thông minh (Onlooker / Shoulder-Surfing Guard)*:** Các ứng dụng thương mại như **EyesOff (£19.99/năm)**, **Gaze Guard** và hệ sinh thái **Windows 11 Presence Sensing / Dell Optimizer / Lenovo Glance** chứng minh nhu cầu thực tế rất cao khi làm việc tại quán cà phê, văn phòng mở hay trên chuyến bay. Gaze đã có sẵn khoảng **80% hạ tầng** (`CameraController` hỗ trợ nhiều khuôn mặt qua `bystanders`, `VNDetectFaceRectanglesRequestRevision3` trả sẵn `yaw`/`pitch`, `FaceTemplateMatcher`, lớp phủ `AppLockShield` và giao diện `NotchCapsuleController`). Đặc biệt, khác với toàn bộ đối thủ chỉ đếm số khuôn mặt, Gaze có thể **phân biệt người đã đăng ký (người thân/đồng nghiệp tin cậy) với người lạ nhìn trộm**.
2. **Tận dụng lợi thế bản địa của macOS 26 và nhóm người dùng kỹ thuật (clamshell / bàn phím rời):** Gaze đã đặt nền tảng `macOS 26.0`, nhưng mới chỉ có duy nhất một `AppIntent` (`ConfirmIdentityIntent`). Việc bổ sung **Focus Filters (`SetFocusFilterIntent`)**, **Control Center (`ControlWidget`)**, **hồ sơ ghim đa camera phần cứng**, **App Lock v2** (phân quyền theo khuôn mặt, lịch trình, nhật ký ảnh xâm nhập) và **Gaze SSH Agent / phê duyệt ký Git** sẽ mở rộng giá trị sử dụng hằng ngày gấp nhiều lần mà không phá vỡ triết lý tối giản, bảo mật của ứng dụng.
3. **Điểm nghẽn nền tảng bắt buộc phải giải quyết trước (P0 Enabler):** Tệp trọng số `Resources/FaceEmbedding.mlmodelc` hiện tại là InsightFace `w600k_r50` (~87 MB, giấy phép nghiên cứu phi thương mại). Việc khảo sát, kiểm chuẩn và mở đường chuyển sang mô hình giấy phép mở thương mại (**AuraFace Apache-2.0** hoặc **EdgeFace BSD-3-Clause**) là điều kiện tiên quyết để Gaze mở rộng phân phối rộng rãi và tích hợp an toàn với nhánh Passkeys/AutoFill đang bàn giao.

> [!IMPORTANT]
> **Nguyên tắc định vị sản phẩm:** Không biến Gaze thành ứng dụng Notch đa năng kiểu *Sapphire* (ôm đồm quản lý cửa sổ, chỉnh âm thanh EQ, tăng sáng XDR, trợ lý AI). Thế mạnh bền vững của Gaze là **Identity, Presence & Privacy Engine chạy hoàn toàn trên thiết bị (on-device)** cho macOS.

---

## 2. Kiểm kê hiện trạng Gaze v0.20.0 và khoảng trống trong mã nguồn

Kiểm tra trực tiếp [Package.swift](../Package.swift), [Resources/Gaze.entitlements](../Resources/Gaze.entitlements) và các module trong `Sources/` cho thấy Gaze là ứng dụng **không sandbox ở tiến trình chính** (phân phối qua DMG + Sparkle 2 với chữ ký EdDSA), kết hợp hai app extension có sandbox là `FinderExtension` (dùng App Group `group.com.pearleseed.Gaze`) và `PasskeyExtension` (bản pilot có provisioning).

| Nhóm chức năng hiện có | Thành phần mã nguồn chính | Điểm mạnh đã đạt | Khoảng trống kỹ thuật phát hiện khi rà mã nguồn |
| --- | --- | --- | --- |
| **Mở khóa Mac & Liveness** | [LockWatcher.swift](../Sources/GazeSecurity/LockWatcher/LockWatcher.swift), [LivenessChallenge.swift](../Sources/GazeRecognition/Liveness/LivenessChallenge.swift), [SpoofDetector.swift](../Sources/GazeRecognition/SpoofDetector.swift), [LockScreenSpace.swift](../Sources/GazeLockScreen/LockScreenSpace.swift) | Anti-spoof fail-closed (CreateML + `DeviceBezelGate` + `GlareCue`), 7 hành động liveness gồm theo dõi mắt (`IrisLandmarks.mlmodelc`), mở khóa đeo khẩu trang, làm sáng màn hình trong tối, phím Space thử lại, khóa sau 6 lần sai. | Trọng số nhận diện `FaceEmbedding.mlmodelc` là InsightFace `w600k_r50` (phi thương mại, 87 MB) theo [insightface.md](licensing/insightface.md); chưa hỗ trợ chuyển đổi mô hình không cần biên dịch lại toàn bộ logic. |
| **Quản lý Camera** | [CameraDevice.swift](../Sources/GazeCamera/CameraDevice.swift), [CameraController.swift](../Sources/GazeCamera/CameraController.swift), [FaceEnrollment.swift](../Sources/GazeRecognition/FaceEnrollment.swift) | Chặn tuyệt đối camera ảo (OBS/CoreMediaIO) và Continuity Camera; có tùy chọn `allowExternalCamera` cho webcam USB khi gập máy (clamshell). | Mỗi hồ sơ chỉ ghim một `cameraID: String` duy nhất và một cờ boolean `allowExternalCamera`; chưa có danh sách ghim nhiều thiết bị phần cứng (vd: Built-in + Studio Display + USB-C dock) cho người hay di chuyển. |
| **Khóa khi rời máy (Walk-Away)** | [PresenceWatcher.swift](../Sources/GazeSecurity/PresenceWatcher.swift), [PresenceAbsenceGate.swift](../Sources/GazeSecurity/PresenceAbsenceGate.swift), [PresenceCheckSchedule.swift](../Sources/GazeSecurity/PresenceCheckSchedule.swift) | Chỉ bật camera sau 20 giây không thao tác, tôn trọng `IOPMCopyAssertionsByProcess` (không ngắt khi xem phim/trình chiếu), xác nhận vắng mặt 4 giây trước khi `ScreenLock.now()`. | Chế độ `.presenceOnly` trong `CameraController.swift` bỏ qua toàn bộ số lượng khuôn mặt và góc đầu (`yaw`/`pitch`); chưa có cảnh báo nhìn trộm, chưa có làm mờ dần màn hình, chưa tự dừng nhạc/video khi khóa. |
| **App Lock** | [AppLockStore.swift](../Sources/GazeCore/AppLockStore.swift), [AppLockWatcher.swift](../Sources/GazeSecurity/AppLockWatcher.swift), [AppLockRecognizer.swift](../Sources/GazeSecurity/AppLockRecognizer.swift), [AppLockShield.swift](../Sources/GazeLockScreen/AppLockShield.swift), [FinderLockExtension.swift](../Sources/FinderExtension/FinderLockExtension.swift) | Lớp phủ bám theo cửa sổ qua `AXObserver`, không cướp focus, có 3 mức khóa lại (`afterQuit`, `afterFiveMinutesInBackground`, `everyTime`), khóa từ menu chuột phải Finder qua `gaze://app-lock/toggle`. | `AppLockRecognizer` **chưa ghi nhật ký thử mở khóa và chưa chụp ảnh kẻ xâm nhập** vào `UnlockAttemptLog`/`IntruderNotice`; không có lịch trình khóa theo giờ/Focus; mọi khuôn mặt đều mở được mọi app (chưa phân quyền theo `FaceEnrollment.id`); chưa có phím tắt khóa nhanh tất cả app; chưa khóa tab/URL nhạy cảm dù đã có `BrowserExtension`. |
| **Ảnh kẻ xâm nhập & Nhật ký** | [UnlockAttemptLog.swift](../Sources/GazeSecurity/UnlockAttemptLog.swift), [IntruderNotice.swift](../Sources/GazeSecurity/IntruderNotice.swift) | Lưu ảnh `.unknownFace`/`.spoofRejected` cục bộ với `completeFileProtection`, tự xóa sau 30 ngày, chỉ hiện thông báo macOS sau khi chủ máy mở khóa để kẻ gian không biết bị chụp. | Chỉ cảnh báo cục bộ khi quay lại máy; chưa có cảnh báo từ xa (webhook/ntfy/Telegram tự chủ); chưa giám sát sự kiện mở nắp máy (Evil-Maid lid-open); chưa tổng hợp sự cố từ App Lock và Admin/`sudo`. |
| **Duyệt Admin & `sudo`** | [AdminPromptApproval.swift](../Sources/GazeSecurity/AdminPromptApproval.swift), [SudoApproval.swift](../Sources/GazeSecurity/SudoApproval.swift), [pam_gaze.c](../Sources/PAM/pam_gaze.c) | Kiểm chứng chặt tiến trình đầu cuối (`com.apple.SecurityAgent`, `/usr/bin/sudo` UID 0 qua `sudo.sock`), hiển thị câu lệnh thực tế trong notch và yêu cầu gật đầu xác nhận. | Chưa mở rộng cơ chế tương đương sang `ssh-agent` / `SSH_ASKPASS` / ký Git commit — điểm đau lớn nhất của lập trình viên dùng Mac ở chế độ gập máy hoặc bàn phím rời không có Touch ID. |
| **Tự động hóa & Hệ sinh thái macOS 26** | [ConfirmIdentityIntent.swift](../Sources/GazeEntry/ConfirmIdentityIntent.swift), [MenuBarContent.swift](../Sources/GazeApp/MenuBarContent.swift) | Đã có 1 App Intent `ConfirmIdentityIntent` (giới hạn 3 lần/phút) và tùy chọn tạm dừng có thời hạn (`15/30/60 phút`). | Thiếu hoàn toàn `ControlWidget` (Control Center macOS 26), `SetFocusFilterIntent` (Focus Filters), các Intent thao tác nhanh (khóa máy, bật chống nhìn trộm, tạm dừng, khóa app), và hook cục bộ theo sự kiện khóa/mở. |
| **Điền mật khẩu & Passkeys (Preview)** | [GazePasskeys](../Sources/GazePasskeys), [PasskeyExtension](../Sources/PasskeyExtension), [BrowserExtension](../BrowserExtension) | Có kho `SecureVault` mã hóa cục bộ gắn từng tài khoản với `FaceEnrollment.id`, tiện ích Chrome/Edge MV3 + Native Messaging, phím tắt `⌃⌥⌘P` cho 1Password/Bitwarden, và Credential Provider cho Safari. | Đang trong giai đoạn nghiệm thu thực địa theo [gaze-handover-roadmap-vi.md](gaze-handover-roadmap-vi.md) (P0 Chrome, P1 Edge & Apple provisioning cho Safari, P2 1Password/Bitwarden). |

---

## 3. Phân tích các ứng dụng và nền tảng cùng chức năng

Khảo sát mở rộng được chia thành **5 nhóm sản phẩm** bao phủ toàn bộ vòng đời trải nghiệm mà người dùng Gaze quan tâm: từ mở khóa máy, bảo vệ khi làm việc ở nơi công cộng, khóa ứng dụng, cảnh báo xâm nhập vật lý đến xác thực cho lập trình viên.

### 3.1. Nhóm 1 — Mở khóa khuôn mặt trực tiếp trên macOS và Linux

- **Sapphire (`cshariq/Sapphire`, `sapphire-app.tech`)**: Ứng dụng đa năng biến Notch của MacBook thành trung tâm điều khiển kiểu Dynamic Island có kèm tính năng *Face ID on Mac* (sử dụng cùng mô hình InsightFace ArcFace trên Apple Neural Engine). Điểm khác biệt là Sapphire đi theo hướng "siêu ứng dụng tiện ích" (tăng sáng XDR 60%, chia cửa sổ Snap Zones, Android Nearby Share, bộ cân bằng âm thanh EQ, kệ kéo thả tệp, nhắc nghỉ mắt 20 phút, và gói trả phí tích hợp Blip AI).
  - *Bài học cho Gaze:* Mô hình "ôm đồm" của Sapphire tạo ra rủi ro phình to quyền hệ thống và loãng thông điệp bảo mật. Gaze thắng bằng sự tập trung, minh bạch mã nguồn MIT và chiều sâu an toàn (anti-spoof fail-closed, `sudo`, App Lock, Passkeys). Tuy nhiên, phản hồi thị trường cho thấy người dùng rất thích **cảm giác tích hợp hệ thống mượt mà từ Notch** và **tính năng bảo vệ mắt/nhắc hiện diện nhẹ nhàng**.
- **Glance (`jonnyoo/glance`, MIT)**: Dự án mở khóa khuôn mặt mã nguồn mở nổi bật nhất bên cạnh Gaze trên macOS 15+. Sử dụng Core ML `w600k_mbf` (MobileFaceNet, chỉ ~13 MB so với 87 MB ResNet-50 của Gaze), có hiệu ứng Notch mượt mà, phím Space thử lại, cấu hình liveness 3 mức (Light/Heavy/Off) và nhiều biến thể khuôn mặt.
  - *Bài học cho Gaze:* Gaze đã hấp thụ tốt các điểm mạnh UI của Glance (nêu rõ trong [NOTICE.md](../NOTICE.md)) và vượt xa về chiều sâu tính năng. Điểm đáng học lại từ Glance là **kích thước gói mô hình gọn nhẹ** (MobileFaceNet / EdgeFace giúp giảm dung lượng tải DMG và giảm nhiệt/pin khi mở rộng sang giám sát hiện diện liên tục).
- **Howdy (`boltgolt/howdy`, Linux PAM)**: Chuẩn mực tham chiếu về xác thực khuôn mặt ở tầng hệ điều hành trên Linux qua PAM (`sudo`, `su`, `polkit`, đăng nhập hệ thống). Hỗ trợ camera hồng ngoại (IR), ngưỡng độ sáng tối (`dark_threshold`), quản trị dòng lệnh (`howdy add/test/disable`), và hồ sơ đa mẫu theo từng tài khoản.
  - *Bài học cho Gaze:* Khả năng quản trị linh hoạt cho người dùng nâng cao (CLI / Shortcuts / trạng thái chẩn đoán rõ ràng theo môi trường ánh sáng và loại dịch vụ xác thực).

### 3.2. Nhóm 2 — Cảm biến hiện diện & chống nhìn trộm (Shoulder-Surfing / Presence Sensing)

- **EyesOff (`eyesoff.app`, £19.99/năm)**: Ứng dụng thương mại chuyên bảo vệ chống nhìn trộm trên macOS và Windows. Dùng pipeline nhẹ cục bộ (phát hiện khuôn mặt + phân loại hướng nhìn để tránh báo giả với người chỉ đi ngang qua). Khi phát hiện kẻ nhìn trộm, ứng dụng cung cấp nhiều mức phản ứng: hiện cảnh báo, làm mờ/che màn hình, chuyển ứng dụng, khóa máy, lưu nhật ký ảnh xâm nhập, và đặc biệt là chế độ **Rear-View Mirror (Gương chiếu hậu)** hiển thị góc nhỏ hình ảnh camera để chủ máy thấy ai đang đứng sau lưng.
- **Gaze Guard (Mac App Store)**: Ứng dụng thanh menu dùng Apple Vision hoàn toàn trên thiết bị. Tự động làm mờ màn hình (hoặc **chỉ làm mờ chọn lọc từng ứng dụng nhạy cảm** như Mail, Notes) khi *chủ máy quay mặt đi* hoặc khi *có người thứ hai nhìn vào màn hình*.
- **iSee (mã nguồn mở Swift + Vision)**: Minh chứng cho việc tích hợp trực tiếp trạng thái phát hiện người nhìn trộm vào **Notch / Dynamic Island của MacBook** bằng hiệu ứng động gọn nhẹ.
- **Windows 11 Presence Sensing + Dell Optimizer + Lenovo Glance (Mirametrix)**: Chuẩn mực ngành trên laptop Windows doanh nghiệp gồm 4 trụ cột:
  1. *Wake on Approach* (đánh thức khi đến gần — yêu cầu phần cứng HPD/ToF luôn bật, Mac không có cảm biến công suất siêu thấp cho lúc sleep sâu).
  2. *Lock on Leave* (tự khóa khi rời đi — Gaze đã có `PresenceWatcher`).
  3. *Onlooker Detection / Privacy Alert & Guard* (cảnh báo và tự làm mờ màn hình khi phát hiện người nhìn sau vai).
  4. *Adaptive Dimming / Look Away Dim* (tự giảm độ sáng khi người dùng rời mắt khỏi màn hình và giữ màn hình sáng khi đang đọc tài liệu).

> [!TIP]
> **Phát hiện trọng yếu:** Mọi đối thủ trong Nhóm 2 đều dùng bộ phát hiện khuôn mặt chung chung — nếu vợ/chồng hoặc đồng nghiệp được phép đứng cạnh xem màn hình, ứng dụng vẫn liên tục làm mờ gây phiền toái. Gaze có sẵn `FaceEnrollmentStore` (tối đa 5 khuôn mặt) và `FaceTemplateMatcher`, nên có thể tạo tính năng **Trusted Bystanders (bỏ qua khuôn mặt đã đăng ký, chỉ cảnh báo/làm mờ với người lạ)** — một lợi thế mà EyesOff, Gaze Guard và iSee chưa có.

### 3.3. Nhóm 3 — Mở khóa cận cảnh & tự động hóa khóa/mở trên macOS

- **Near Lock (iOS + macOS BLE)**: Nổi bật với bộ tiện ích đi kèm vòng đời khóa/mở máy: *Intruder Selfie*, **Wi-Fi Safe Zones** (giảm rào cản khi ở mạng nhà), và **tự dừng nhạc/video (Spotify, Apple Music, VLC) khi khóa máy — phát tiếp khi mở khóa**.
- **Unlox (trước đây là MacID)**: Tập trung xác thực sinh trắc học (Touch ID / Face ID trên iPhone) để mở nhiều máy Mac; hiện mang kiến trúc cũ (cần Rosetta 2 trên Apple Silicon).
- **BLEUnlock (mã nguồn mở macOS)**: Không cần cài ứng dụng trên điện thoại (dùng tín hiệu RSSI của bất kỳ thiết bị BLE nào như iPhone, Apple Watch, tai nghe), cực kỳ được nhóm *power user* ưa chuộng nhờ 2 tính năng: **tự dừng/phát lại Media khi khóa/mở** và **chạy shell script tùy chỉnh theo sự kiện khóa/mở máy**.

### 3.4. Nhóm 4 — Khóa ứng dụng & Phòng thủ vật lý ("Evil Maid")

- **Cisdem AppCrypt (macOS & Windows)**: Kết hợp **App Lock + Website Blocker** trên các trình duyệt phổ biến (Safari, Chrome, Edge, Brave, Arc). Ba điểm vượt trội trực tiếp so với App Lock hiện tại của Gaze:
  1. **Lịch trình khóa (Schedules)** chung và riêng theo từng ứng dụng (ví dụ: khóa ứng dụng cá nhân trong giờ họp/làm việc).
  2. **Chụp ảnh kẻ xâm nhập ngay khi mở sai App Lock** (không chỉ ở màn hình khóa hệ thống).
  3. **Khóa theo website/URL** bên cạnh khóa toàn bộ ứng dụng.
- **Objective-See DoNotDisturb (và OverSight)**: Chuẩn mực bảo mật vật lý của Patrick Wardle trên macOS. DoNotDisturb giám sát sự kiện **mở nắp MacBook (lid-open)** để chống tấn công "Evil Maid", tự bỏ qua nếu chủ máy mở bằng Touch ID ngay sau đó, hỗ trợ **chạy script hành động tùy chỉnh** và từng có cảnh báo đẩy từ xa. DoNotDisturb đã ngừng cập nhật từ thời Big Sur/Monterey, để lại **khoảng trống lớn trên macOS 26 Apple Silicon** mà Gaze có thể lấp đầy một cách tự nhiên.

### 3.5. Nhóm 5 — Xác thực sinh trắc học cho Developer & Quản lý bí mật

- **Secretive (mã nguồn mở macOS)**: Tạo khóa SSH không thể trích xuất ngay bên trong **Secure Enclave**, tích hợp `ssh-agent` và hiện hộp thoại sinh trắc học (Touch ID / Apple Watch) mỗi khi ký kết nối SSH hoặc ký Git commit.
- **1Password SSH Agent**: Chặn yêu cầu SSH / ký Git bằng xác thực sinh trắc học, có **cửa sổ tin cậy tạm thời (approval timeout)** để tránh hỏi liên tục trong một phiên đẩy mã nguồn bận rộn.
- *Khoảng trống rõ rệt cho Gaze:* Người dùng MacBook gập máy (clamshell) hoặc dùng bàn phím cơ rời **không có nút Touch ID trên tay**. Gaze đã giải quyết xuất sắc `sudo` qua `pam_gaze.c` + `SudoApproval`, nhưng ngay khi người dùng gõ `git push` hay `ssh prod`, họ lại rơi về nhập mật khẩu thủ công.

### 3.6. Ma trận so sánh tính năng toàn thị trường

> Ký hiệu: **Có** = hỗ trợ đầy đủ · **Một phần** = có nền tảng nhưng còn thiếu tính năng sâu · **Preview** = đã có mã, đang nghiệm thu · **Không** = chưa hỗ trợ · **N/A** = ngoài nền tảng macOS.

| Tính năng / Năng lực | Gaze `v0.20` | Sapphire | Glance | EyesOff / Gaze Guard | Win11 / Dell / Lenovo | BLEUnlock / Near Lock | Cisdem AppCrypt | DoNotDisturb | Secretive / 1P SSH |
| --- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| Mở khóa Mac bằng khuôn mặt (on-device) | **Có** | **Có** | **Có** | Không | N/A (Win) | Không (BLE) | Không | Không | Không |
| Anti-spoof fail-closed + thử thách chuyển động/mắt | **Có** | Một phần | Một phần | Không | IR/3D (Win) | Không | Không | Không | Không |
| Giao diện Notch / Dynamic Island trên màn hình khóa | **Có** | **Có** | **Có** | Một phần (iSee) | N/A | Không | Không | Không | Không |
| Khóa khi rời máy (Walk-Away Lock) | **Có** | Không | Không | **Có** | **Có** | **Có** (RSSI) | Không | Không | Không |
| **Chống nhìn trộm (Onlooker Alert & Screen Blur)** | **Không** | Không | Không | **Có** | **Có** | Không | Không | Không | Không |
| **Phân biệt người quen (enrolled) vs người lạ khi nhìn trộm** | **Không** *(sẵn lõi)* | Không | Không | Không | Không | Không | Không | Không | Không |
| **Làm mờ khi quay đi / Giữ sáng khi đang đọc** | **Không** | Nhắc nghỉ mắt | Không | **Có** (Gaze Guard) | **Có** | Không | Không | Không | Không |
| **App Lock (cơ bản + Finder)** | **Có** | Không | Không | Một phần (chọn app mờ) | Không | Không | **Có** | Không | Không |
| **App Lock nâng cao (Lịch trình / Theo mặt / Ảnh sai / URL)** | **Không** | Không | Không | Không | Không | Không | **Có** | Không | Không |
| **Ảnh kẻ xâm nhập (cục bộ)** | **Có** *(chỉ Lock Screen)* | Không | Không | **Có** (EyesOff) | Không | **Có** (Near Lock) | **Có** | Script | Không |
| **Cảnh báo xâm nhập từ xa & Giám sát mở nắp (Evil-Maid)** | **Không** | Không | Không | Không | Không | Một phần | Không | **Có** *(cũ)* | Không |
| **Duyệt quyền Admin & `sudo` bằng khuôn mặt** | **Có** | Không | Không | Không | N/A | Không | Không | Không | Không |
| **Phê duyệt SSH Agent / Git Signing bằng khuôn mặt** | **Không** | Không | Không | Không | Không | Không | Không | Không | **Có** *(Touch ID)* |
| **Điền mật khẩu website & Passkeys** | **Preview** | Không | Không | Không | Passkeys (Win) | Không | Không | Không | 1Password |
| **Hồ sơ đa camera phần cứng (Built-in + Dock/Studio Display)** | **Một phần** | Một phần | Một phần | Một phần | HPD/IR | N/A | N/A | N/A | N/A |
| **Focus Filters, Control Center macOS 26 & Shortcuts đầy đủ** | **Một phần** *(1 Intent)* | Không | Không | Không | Intune (Win) | Script (BLE) | Không | Script | Không |
| **Tự dừng/phát Media & Hook tự động hóa khi khóa/mở** | **Không** | Media Notch | Không | Không | Không | **Có** | Không | Script | Không |
| **Giấy phép mô hình nhận diện sạch cho phân phối rộng** | **Chưa** *(w600k_r50)* | Chưa rõ | Chưa *(w600k_mbf)* | **Có** (Vision/YuNet) | OS Native | N/A | N/A | N/A | N/A |

### 3.7. Tổng hợp nhu cầu cộng đồng và ràng buộc trải nghiệm đặc thù trên macOS

Phân tích các thảo luận cộng đồng (`r/macapps`, `r/MacOSApps`, `r/macbook`) và tài liệu nền tảng Apple cho thấy 3 rào cản thực tế mà bất kỳ tính năng mới nào của Gaze cũng phải thiết kế giải pháp ngay từ đầu:

1. **Đèn LED xanh camera không thể tắt bằng phần mềm:** Kiến trúc phần cứng Apple bắt buộc bật đèn xanh mỗi khi camera lấy khung hình. Do đó, mọi tính năng giám sát nền (như *Onlooker Guard* hay *Look-Away Dim*) **tuyệt đối không bật mặc định**, phải có cơ chế bật/tắt tức thì (Control Center / Focus Filter / phím tắt), và dùng lấy mẫu theo chu kỳ thấp (*duty-cycling*) hoặc chế độ *Public Mode* rõ ràng để người dùng không có cảm giác bị theo dõi hay tụt pin.
2. **Xung đột không gian Notch với các ứng dụng khác:** [RELEASE_NOTES.md](RELEASE_NOTES.md) đã ghi nhận Gaze và các ứng dụng như Atoll / NotchNook / Boring.Notch cùng chia sẻ dải màn hình quanh camera. Do đó, cảnh báo thời gian thực trên desktop (như Onlooker Alert) phải hỗ trợ tùy chọn hiển thị tối giản (kiểu `ear` bên cạnh tai thỏ hoặc thanh trạng thái) và tự ẩn nhanh thay vì chiếm vĩnh viễn vùng Notch.
3. **Các giới hạn API mới của macOS 15.4–26:**
   - `MediaRemote.framework` đã chặn các ứng dụng không có entitlement hệ thống đọc metadata *Now Playing* (`MRMediaRemoteGetNowPlayingInfo` trả lỗi `Operation not permitted`). Tính năng dừng nhạc khi rời máy không được phụ thuộc vào private read API này.
   - `CoreWLAN` trả về `nil` cho SSID Wi-Fi trừ khi ứng dụng xin **Location Services** và có entitlement `com.apple.developer.networking.wifi-info` (rất dễ gặp trục trặc với bản build ký cục bộ/ad-hoc).
   - `Continuity Camera` trên macOS không mở luồng độ sâu thô (`AVCaptureDepthDataOutput`) từ cảm biến TrueDepth của iPhone sang app macOS.

---

## 4. Phân tích khoảng trống và ưu tiên hóa danh mục tính năng mới

### 4.1. Khung đánh giá và xếp hạng (8 tính năng đề xuất)

Thang điểm từ 1–5 (5 là tốt nhất; riêng cột **Rủi ro** thì mức Thấp/Trung bình/Cao phản ánh độ phức tạp về pin, bảo mật hoặc ký phát hành).

| Mã | Tên tính năng đề xuất | Tầng ưu tiên | Giá trị người dùng | Khác biệt đối thủ | Tái sử dụng mã Gaze | Khả thi macOS 26 | Rủi ro vận hành |
| :---: | --- | :---: | :---: | :---: | :---: | :---: | :---: |
| **F0** | **Chuyển đổi mô hình nhận diện giấy phép mở (AuraFace / EdgeFace) & bộ chuyển đổi phiên bản** | **P0 Nền tảng** | 4/5 *(gọn nhẹ, nhanh)* | 4/5 | 5/5 | 5/5 | Trung bình *(cần đo FAR/FRR)* |
| **F1** | **Onlooker & Shoulder-Surfing Guard (Chống nhìn trộm phân biệt người quen/lạ)** | **Tier 1** | 5/5 | **5/5** | **5/5** | 5/5 | Trung bình *(pin & đèn LED xanh)* |
| **F2** | **macOS 26 Native Context & Quick Controls (`SetFocusFilterIntent`, `ControlWidget`, Bộ `AppIntents`)** | **Tier 1** | 5/5 | 4/5 | 4/5 | 5/5 | Thấp *(lưu ý cache extension)* |
| **F3** | **App Lock v2 (Phân quyền theo khuôn mặt, Lịch trình, Ảnh xâm nhập App Lock, Khóa nhanh & Khóa URL)** | **Tier 1** | 5/5 | 4/5 | 5/5 | 5/5 | Thấp |
| **F4** | **Multi-Camera Hardware Pinning Profiles (Đa camera tin cậy cho Clamshell / Studio Display)** | **Tier 1** | 4/5 | 4/5 | 4/5 | 5/5 | Thấp *(giữ chặt anti-injection)* |
| **F5** | **Gaze SSH Agent & Git Signing Approval (Phê duyệt SSH / Git bằng khuôn mặt)** | **Tier 2** | 4/5 *(Dev cao)* | **5/5** | 4/5 | 4/5 | Trung bình *(ràng buộc mật mã)* |
| **F6** | **Security Incident Center + Cảnh báo từ xa Zero-Cloud (Webhook/ntfy/Telegram) & Giám sát mở nắp** | **Tier 2** | 4/5 | 4/5 | 4/5 | 4/5 | Thấp–Trung bình *(chống lộ ảnh)* |
| **F7** | **Presence Workflow Actions (Tự dừng Media an toàn, Look-Away Dim / Giữ sáng khi đọc, Local Hooks)** | **Tier 2** | 4/5 | 3/5 | 4/5 | 4/5 | Trung bình *(tránh MediaRemote SPI)* |

### 4.2. Các tính năng cố ý KHÔNG triển khai (Explicit Non-Goals)

| Tính năng từ đối thủ | Đại diện | Lý do loại bỏ có cơ sở kỹ thuật & sản phẩm |
| --- | --- | --- |
| Biến Notch thành bộ tiện ích đa năng (Window Snap, Audio EQ, XDR Boost, File Shelf, AI chat) | Sapphire, NotchNook | Phá vỡ bản sắc sản phẩm bảo mật của Gaze, tăng mạnh diện tích tấn công, tạo xung đột với app Notch mà người dùng đã cài sẵn. |
| Dùng Continuity Camera (iPhone) làm cảm biến xác thực khuôn mặt | Đề xuất thường gặp từ người dùng | Đã kiểm chứng với [CameraDevice.swift](../Sources/GazeCamera/CameraDevice.swift) và AVFoundation: Continuity Camera truyền qua cầu không dây/XPC, **không cung cấp raw depth (`AVCaptureDepthDataOutput`)** cho app macOS và làm suy yếu tuyến phòng thủ chống chèn khung hình. |
| Safe Zone mặc định theo tên Wi-Fi (SSID qua `CoreWLAN`) | Near Lock | Bắt buộc xin quyền Location Services nhạy cảm, yêu cầu entitlement `wifi-info` khó hoạt động ổn định trên bản DMG ad-hoc. **Focus Filters (`SetFocusFilterIntent`) kết hợp nhận diện ngữ cảnh phần cứng (màn hình/dock)** giải quyết tới ~90% nhu cầu mà không cần xin quyền Vị trí. |
| Xây dựng ứng dụng đồng hành iOS/watchOS đóng kín để mở khóa qua BLE | Near Lock, Unlox | macOS đã có sẵn Apple Watch Auto-Unlock ở mức hệ thống; việc duy trì thêm hai nền tảng iOS/watchOS và App Store sẽ làm loãng nguồn lực cốt lõi. Nếu cần sau này (Phase 3+), chỉ cân nhắc đọc tín hiệu BLE thụ động không cần app điện thoại kiểu BLEUnlock để hỗ trợ xác nhận Walk-Away. |

---

## 5. Thiết kế kiến trúc và bản thiết kế triển khai chi tiết

### 5.1. Kiến trúc mở rộng trên 10 module hiện có của Gaze

Các tính năng mới được thiết kế để cắm trực tiếp vào đồ thị phụ thuộc trong [Package.swift](../Package.swift), không tạo phụ thuộc vòng và bảo toàn ranh giới bảo mật fail-closed hiện tại.

```mermaid
flowchart TD
    subgraph Entry["Tầng Entry & App Extensions"]
        GazeEntry["GazeEntry (AppIntents + SetFocusFilterIntent)"]
        ControlsExt["GazeControls.appex (ControlWidget macOS 26 - tùy chọn)"]
        FinderExt["FinderExtension (hiện có)"]
        PasskeyExt["PasskeyExtension (pilot hiện có)"]
        BrowserExt["BrowserExtension MV3 (mở rộng URL Lock tùy chọn)"]
    end

    subgraph App["Tầng Ứng dụng & Cài đặt"]
        GazeApp["GazeApp (Settings, MenuBar, Incident Center, SSH UI)"]
    end

    subgraph Security["GazeSecurity (Điều phối & Chính sách)"]
        LockWatcher["LockWatcher (hiện có)"]
        Presence["PresenceWatcher + OnlookerGuard + WorkflowHooks"]
        AppLock["AppLockWatcher + AppLockScheduler + AppLockRecognizer"]
        Approvals["AdminPromptApproval + SudoApproval + GazeSSHAgent"]
        Incidents["UnlockAttemptLog + IntruderNotice + RemoteAlertDispatcher + LidOpenWatcher"]
    end

    subgraph CoreVision["Lõi Camera, Nhận diện & Giao diện"]
        Camera["GazeCamera (Multi-Camera Trust + Presence/Onlooker Pose Output)"]
        Recognition["GazeRecognition (Pluggable Embedder: AuraFace / EdgeFace + Bystander Matcher)"]
        LockScreen["GazeLockScreen (NotchCapsule + AppLockShield + PrivacyVeilOverlay)"]
        Core["GazeCore (Preferences, FocusPolicy, CameraPinStore, SecureVault)"]
    end

    GazeEntry --> GazeApp
    ControlsExt -.->|"App Group: group.com.pearleseed.Gaze"| Core
    BrowserExt -.->|"Native Messaging"| GazeApp
    GazeApp --> Security
    Security --> Camera
    Security --> Recognition
    Security --> LockScreen
    Security --> Core
    Recognition --> Camera
    LockScreen --> Core
```

---

### 5.2. Chi tiết triển khai F0 (P0 Enabler) — Nền tảng mô hình nhận diện giấy phép mở

- **Bối cảnh & vấn đề:** [insightface.md](licensing/insightface.md) đã xác nhận `Resources/FaceEmbedding.mlmodelc` là InsightFace `w600k_r50` (87 MB, phi thương mại). Điều này chặn phát hành thương mại/rộng rãi và cản trở việc triển khai Passkeys công khai.
- **Lựa chọn mô hình thay thế đã kiểm chứng:**
  1. **Ứng viên 1 — `fal/AuraFace-v1` (Apache 2.0):** Vector 512 chiều chuẩn ArcFace, tương thích cấu trúc đầu vào `112×112` của [FaceAligner.swift](../Sources/GazeRecognition/FaceAligner.swift) và [FaceEmbedder.swift](../Sources/GazeRecognition/FaceEmbedder.swift). Phù hợp nếu ưu tiên độ chính xác tiệm cận `w600k_r50`.
  2. **Ứng viên 2 — `otroshi/edgeface` (`edgeface_s` / `edgeface_base`, BSD-3-Clause):** Tối ưu riêng cho thiết bị biên, dung lượng và độ trễ nhỏ hơn nhiều trên Apple Neural Engine — đặc biệt có lợi cho **F1 (Onlooker Guard)** khi phải so khớp nhiều khuôn mặt trong khung hình mà ít tốn pin.
  3. **Ứng viên 3 — `OpenCV Zoo SFace` (Apache 2.0):** 128 chiều, rất nhẹ, dùng làm phương án dự phòng nếu cần gói siêu nhẹ, nhưng độ phân tách impostor yếu hơn hai ứng viên trên.
- **Thiết kế kỹ thuật:**
  - Tái sử dụng trường `FaceEnrollment.embedder: String` vốn đã có sẵn trong [FaceEnrollment.swift](../Sources/GazeRecognition/FaceEnrollment.swift) (dòng 25) để đánh dấu phiên bản mô hình (`"edgeface-s-v1"` / `"auraface-v1"`).
  - Bổ sung lớp trừu tượng hóa tiền xử lý theo descriptor (`ModelDescriptor`: kích thước ảnh, công thức chuẩn hóa `(x - mean) / std`, chiều vector, ngưỡng cosine chuẩn đã hiệu chỉnh theo FAR/FRR thực tế) vào `Sources/GazeRecognition/FaceEmbedder.swift` thay vì hard-code `(x - 127.5) / 128.0` và ngưỡng `0.45`.
  - **Quy trình nâng cấp không làm gián đoạn người dùng:** Khi bản cập nhật chuyển sang mô hình mới, Gaze hiển thị banner rõ ràng yêu cầu đăng ký lại khuôn mặt (không tự động trộn vector từ hai mô hình khác nhau), đồng thời giữ cơ chế đăng ký song song trong bản beta để thu thập đối chuẩn trên máy thử.
- **Kiểm thử & nghiệm thu:**
  - Xây dựng bộ đánh giá ngoại tuyến trên tập chuẩn công khai (LFW / AgeDB-30 / CFP-FP + tập ảnh ánh sáng yếu/đeo kính/khẩu trang cục bộ) đo: FAR tại ngưỡng mặc định (`< 0.1%`), FRR trên người dùng thật (`< 3%`), độ trễ suy luận p95 trên Apple Silicon (`< 15 ms`), và dung lượng gói cài đặt giảm tối thiểu 50% nếu chọn EdgeFace.
  - Bổ sung unit test trong `Tests/GazeRecognitionTests` xác minh bất đồng `embedder.identifier` luôn fail-closed (từ chối mở khóa, yêu cầu đăng ký lại).

---

### 5.3. Chi tiết triển khai F1 (Tier 1 — Đột phá #1) — Onlooker & Shoulder-Surfing Guard

- **Bài toán & trải nghiệm người dùng:** Khi làm việc tại nơi công cộng (quán cà phê, sân bay, văn phòng mở), người dùng bật **Privacy Guard** (bằng Control Center, menu bar, Focus Mode *"Public / Café"*, hoặc phím tắt nhanh). Gaze giám sát khuôn mặt thứ hai xuất hiện phía sau và **đang hướng mặt về phía màn hình**.
  - Nếu khuôn mặt thứ hai khớp với một hồ sơ đã đăng ký và được đánh dấu *"Trusted Bystander"* trong `FaceEnrollmentStore` → **bỏ qua, không làm phiền**.
  - Nếu là khuôn mặt lạ và duy trì hướng nhìn về màn hình vượt quá ngưỡng chống nhiễu (vd: `0.6–1.0 giây` để bỏ qua người đi lướt ngang) → kích hoạt phản ứng theo cấu hình:
    1. **Nhẹ (Notch Alert):** Hiện biểu tượng mắt cảnh báo màu hổ phách ở tai thỏ/ear (`NotchCapsuleController`), không che nội dung đang làm việc.
    2. **Trung bình (Selective App Blur):** Tự động bật lớp phủ mờ (`AppLockShield` hoặc `PrivacyVeilOverlay`) **chỉ che các ứng dụng thuộc danh sách nhạy cảm** (ví dụ: Messages, Mail, Slack, 1Password, trình duyệt đang mở ngân hàng) — thừa hưởng nguyên lý mạnh nhất của *Gaze Guard* trên hạ tầng sẵn có của Gaze.
    3. **Mạnh (Full-Screen Privacy Veil + Rear-View Peek tùy chọn):** Làm mờ toàn màn hình ngay lập tức, kèm tùy chọn hiện khung xem trước camera thu nhỏ (kiểu *Rear-View Mirror* của *EyesOff*) trong 3 giây để chủ máy biết ai đang đứng sau, và tùy chọn lưu ảnh vào nhật ký sự cố.
  - Khi người lạ rời khỏi vùng nhìn liên tục trong `2 giây` (hoặc chủ máy nhấn phím tắt bỏ qua nhanh), lớp mờ tự gỡ êm ái.
- **Thiết kế kỹ thuật & tận dụng mã nguồn sẵn có:**
  - **`Sources/GazeCamera/CameraController.swift`**: Mở rộng `CameraAnalysisMode` thêm trường hợp `.presenceAndOnlooker` (hoặc nâng cấp `PresenceObservation`) để trả về danh sách rút gọn `[DetectedFaceSummary]` gồm `boundingBox`, `yaw`, `pitch` trực tiếp từ `VNDetectFaceRectanglesRequestRevision3` (vốn đã cấu hình sẵn ở dòng 742–746!).
  - **Pipeline 2 tầng tiết kiệm pin (Two-Stage Gate):**
    - *Tầng 1 (Siêu nhẹ — Vision rectangles, 1–2 FPS thích ứng):* Chỉ chạy `VNDetectFaceRectanglesRequest`. Không cấp phát Core ML, không giải mã embedding khi chỉ có 1 khuôn mặt (tối ưu CPU/ANE và pin).
    - *Tầng 2 (Kích hoạt theo sự kiện — Core ML):* Chỉ khi phát hiện `>= 2` khuôn mặt và có khuôn mặt phụ vượt qua bộ lọc diện tích (`boundingBox.height >= minOnlookerHeight`) + góc nhìn hướng vào màn hình (`|yaw| < 35°`, `|pitch| < 30°`) mới chạy `FaceTemplateMatcher` kiểm tra xem đó có phải khuôn mặt đã đăng ký hay không.
  - **`Sources/GazeSecurity/OnlookerGuard.swift`** *(mới)*: Máy trạng thái có hysteresis (chống nhấp nháy) + quản lý chu kỳ pin: tự tạm dừng khi ứng dụng khác đang giữ camera gọi video (Zoom/Meet/FaceTime — phối hợp với `ForegroundCameraClaim`), hoặc khi pin dưới ngưỡng người dùng chọn (vd: `< 20%`), hoặc khi đang chia sẻ màn hình.
  - **`Sources/GazeLockScreen/PrivacyVeilOverlay.swift`** *(mới, chia sẻ nguyên lý với [AppLockShield.swift](../Sources/GazeLockScreen/AppLockShield.swift))*: Lớp phủ kính mờ (Liquid Glass / frosted blur) không cướp focus bàn phím cho chế độ toàn màn hình hoặc từng cửa sổ nhạy cảm.
  - **`Sources/GazeCore/Preferences.swift`**: Thêm `onlookerGuardEnabled` (mặc định `false`), `onlookerAction` (`.notchAlert`, `.blurSensitiveApps`, `.blurFullScreen`), `onlookerTrustEnrolledFaces` (mặc định `true`), `onlookerRearViewMirror` (mặc định `false`), `onlookerBatteryCutoffPercent`.
- **Bảo mật, quyền riêng tư & UX minh bạch:**
  - Giải thích rõ ngay tại nút bật về **đèn LED xanh camera** của Apple và mức tiêu thụ pin; gợi ý gắn với Focus Mode *"Quán cà phê / Đi công tác"* (F2) để chỉ bật khi thực sự cần.
  - Không lưu khung hình nền xuống đĩa; ảnh sự cố chỉ ghi khi người dùng bật tường minh và áp dụng chung chính sách mã hóa + tự xóa 30 ngày của `UnlockAttemptLog`.
- **Kiểm thử & nghiệm thu:**
  - Unit test trong `Tests/GazeCameraTests` và `Tests/GazeSecurityTests` cho bộ lọc góc nhìn (`yaw`/`pitch`), ngưỡng hysteresis (người đi ngang `< 0.5s` không kích hoạt), ngoại lệ `Trusted Bystander`, và nhường quyền camera khi gọi video.
  - Đo thực địa trên MacBook Apple Silicon: tiêu thụ CPU trung bình tầng 1 `< 3%` ở 1–2 FPS, độ trễ từ lúc người thứ hai nhìn vào đến khi làm mờ `< 800 ms`.

---

### 5.4. Chi tiết triển khai F2 (Tier 1 — Đột phá #2) — macOS 26 Context Policies (`SetFocusFilterIntent`, `ControlWidget` & `AppIntents`)

- **Bài toán & trải nghiệm người dùng:** Người dùng ở nhà muốn Gaze mở khóa nhanh (1 chuyển động, tắt chống nhìn trộm), khi ra quán cà phê muốn bật tối đa bảo vệ (2 chuyển động, bật Onlooker Guard, khóa rời máy 20 giây), còn khi thuyết trình/họp online muốn tắt Walk-Away Lock nhưng khóa chặt Messages/Slack/Mail. Thay vì yêu cầu quyền Vị trí Wi-Fi phức tạp như *Near Lock*, Gaze khai thác **Focus Modes bản địa của macOS** và **Control Center mới trên macOS 26 Tahoe**.
- **Thiết kế kỹ thuật:**
  - **`Sources/GazeCore/FocusPolicyOverride.swift`** *(mới)*: Lớp ghi đè chính sách tạm thời (runtime overlay) nằm trên `Preferences` — không ghi đè vĩnh viễn cài đặt gốc của người dùng; khi thoát Focus Mode, Gaze tự khôi phục cấu hình chuẩn.
  - **`Sources/GazeEntry/GazeFocusFilterIntent.swift`** *(mới, tuân thủ `SetFocusFilterIntent`)*: Cho phép người dùng cấu hình trong *System Settings → Focus → Add Filter → Gaze*:
    - Chế độ bảo vệ: *Giữ mặc định* / *Thuyết trình (tắt Walk-Away, bật App Lock, tắt Onlooker)* / *Nơi công cộng (bật Onlooker Guard + Walk-Away + 2 chuyển động)* / *Tạm dừng Gaze*.
    - Tùy chọn bật/tắt Onlooker Guard, Walk-Away Lock và App Lock độc lập.
  - **`Sources/GazeEntry/GazeControlIntents.swift`** *(mới, mở rộng từ [ConfirmIdentityIntent.swift](../Sources/GazeEntry/ConfirmIdentityIntent.swift))*:
    - `ToggleOnlookerGuardIntent` (`SetValueIntent` — dùng được cho cả Shortcuts và `ControlWidgetToggle`).
    - `ToggleWalkAwayLockIntent` (`SetValueIntent`).
    - `PauseGazeIntent` (`AppIntent` nhận `PauseSpan` `AppEnum`: 15/30/60 phút — tuân thủ đúng nguyên tắc trong `Preferences.swift` là **không cho phép tạm dừng vô thời hạn**!).
    - `LockMacNowIntent` & `LockAllProtectedAppsIntent` (`AppIntent` — khóa lập tức không cần chạm menu).
    - `QuickPrivacyBlurIntent` (`AppIntent` — "Boss Key" làm mờ toàn màn hình ngay tức thì, mở lại bằng khuôn mặt hoặc phím Esc/Touch ID).
  - **Target mới `Sources/GazeControls/` (`GazeControls.appex` — WidgetKit `ControlWidget` cho macOS 26):**
    - Cung cấp 3 nút kéo-thả vào Control Center & Menu Bar macOS 26: *Privacy Guard (Toggle)*, *Pause Gaze 15m (Button)*, *Quick Blur / Lock Apps (Button)*.
    - Đồng bộ trạng thái với app chính qua App Group `group.com.pearleseed.Gaze` (tái sử dụng đúng cơ chế đã vận hành ở `FinderExtension`) và thông báo ngược qua `DistributedNotificationCenter` hoặc `CFNotificationCenter`.
- **Ràng buộc bảo mật & ký ứng dụng:**
  - Mọi intent có khả năng *giảm* mức độ bảo mật (ví dụ: tạm dừng Gaze hoặc tắt Onlooker Guard) phải kiểm tra ranh giới an toàn; riêng thao tác *tắt hoàn toàn App Lock* hoặc *sửa danh sách app khóa* vẫn bắt buộc xác thực chủ máy (`BiometricGate`), không cho phép Shortcut tự ý gỡ bảo vệ.
  - Với `GazeControls.appex`, ghi chú rõ điều kiện đăng ký extension trên macOS 26 (cần đóng gói chuẩn trong `build.sh` và kiểm chứng riêng với chữ ký ad-hoc vs Developer ID, tương tự cách Gaze đang tách bạch `PasskeyExtension`).
- **Kiểm thử & nghiệm thu:**
  - Unit test trong `Tests/GazeCoreTests` kiểm chứng `FocusPolicyOverride` (áp dụng, xếp chồng và hoàn nguyên khi thoát Focus không làm sai lệch `Preferences`).
  - Kiểm thử trên macOS 26 thật: chuyển qua lại 3 Focus Mode, bật/tắt từ Control Center, gọi từ ứng dụng Shortcuts và Spotlight.

---

### 5.5. Chi tiết triển khai F3 (Tier 1 — Đột phá #3) — App Lock v2

- **Bài toán & trải nghiệm người dùng:** Đối chiếu với *Cisdem AppCrypt* và mã nguồn hiện tại của Gaze cho thấy 4 nâng cấp mang lại giá trị rõ rệt nhất:
  1. **Ảnh & Nhật ký kẻ xâm nhập cho App Lock:** Khi ai đó cố mở ứng dụng bị khóa và quét mặt thất bại (`machine.recordFaceMiss(bundleID)` trong [AppLockRecognizer.swift](../Sources/GazeSecurity/AppLockRecognizer.swift)), Gaze ghi sự kiện vào `UnlockAttemptLog` (gắn nhãn `source: .appLock(bundleID)`) và kích hoạt chụp ảnh theo chính sách ảnh hiện có.
  2. **Phân quyền ứng dụng theo từng khuôn mặt (Per-Face App Access):** Hiện tại Gaze cho phép đăng ký tới 5 khuôn mặt (`FaceEnrollmentStore.maximumFaces = 5`), và bất kỳ khuôn mặt nào cũng mở được mọi ứng dụng bị khóa. Nâng cấp cho phép gắn từng app (hoặc nhóm app "Chỉ chủ máy") với tập `allowedFaceIDs: Set<UUID>` — tái sử dụng chính mẫu ràng buộc `FaceEnrollment.id` đã làm ở `WebsitePasswordStore`! (Ví dụ: máy dùng chung trong gia đình có thể cho phép cả hai người mở máy, nhưng chỉ chủ tài khoản mở được 1Password, Banking hay Messages).
  3. **Lịch trình khóa & Nhóm ứng dụng theo ngữ cảnh (Schedules & Profiles):** Hỗ trợ khóa theo khung giờ/ngày trong tuần (vd: tự động khóa ứng dụng cá nhân trong giờ hành chính 9h–18h hoặc khóa ứng dụng công việc sau 20h) và kết nối trực tiếp với Focus Filters (F2).
  4. **Phím tắt khóa toàn bộ tức thì (`Lock All Protected Apps`) + Khóa website nhạy cảm tùy chọn qua `BrowserExtension`:** Tận dụng tiện ích Chrome/Edge MV3 vốn đã có trong [BrowserExtension](../BrowserExtension) để thêm chế độ *Locked Origins* (khi mở tab thuộc tên miền khóa như `mail.google.com`, `web.whatsapp.com`, tiện ích phủ màn hình che DOM cho tới khi Gaze xác minh khuôn mặt qua Native Messaging).
- **Thiết kế kỹ thuật:**
  - **`Sources/GazeCore/AppLockStore.swift`**: Nâng cấp cấu trúc dữ liệu từ `Set<String>` sang `[AppLockRule]` có khả năng tương thích ngược khi giải mã (`bundleID`, `relockPolicyOverride: AppLockRelockPolicy?`, `allowedFaceIDs: Set<UUID>?`, `schedule: AppLockSchedule?`). Giữ bản sao `lockedBundleIDs` trên App Group cho `FinderExtension` để không phá vỡ menu chuột phải Finder.
  - **`Sources/GazeSecurity/AppLockRecognizer.swift`**: Truyền `allowedFaceIDs` vào `UnlockFrameEvaluator` (lọc `store.faces` đúng theo quy tắc từng app), đồng thời gọi `UnlockAttemptLog.shared.record(...)` khi `sawFace == true` mà không khớp hoặc bị `spoofRejected`.
  - **`Sources/GazeSecurity/AppLockScheduler.swift`** *(mới)*: Đánh giá lịch trình theo đồng hồ hệ thống và đăng ký thông báo thức giấc (`NSWorkspace.didWakeNotification`) để cập nhật chính xác trạng thái khóa ngay sau khi máy ngủ dậy.
- **Bảo mật & giới hạn minh bạch:** Giữ nguyên lời giải thích trung thực trong `AppLockWatcher.privacyNote` (App Lock và Browser Origin Lock là lớp bảo vệ quyền riêng tư giao diện, không phải mã hóa dữ liệu ổ đĩa); mọi thay đổi quy tắc khóa vẫn yêu cầu xác thực qua `BiometricGate`.
- **Kiểm thử & nghiệm thu:**
  - Mở rộng `Tests/GazeCoreTests` và `Tests/GazeSecurityTests` cho giải mã ngược dữ liệu cũ, phân quyền 2 khuôn mặt khác nhau trên cùng máy, lịch trình xuyên nửa đêm, và ghi nhận thất bại vào `UnlockAttemptLog`.

---

### 5.6. Chi tiết triển khai F4 (Tier 1 — Đột phá #4) — Multi-Camera Hardware Pinning Profiles

- **Bài toán & trải nghiệm người dùng:** Rất nhiều người dùng MacBook làm việc theo mô hình lai: mang máy ra ngoài dùng camera tích hợp, về bàn làm việc thì gập máy (clamshell) cắm vào Apple Studio Display hoặc màn hình rời có webcam USB-C. Hiện tại [CameraDevice.swift](../Sources/GazeCamera/CameraDevice.swift) chỉ kiểm tra một `pinnedID` duy nhất và một công tắc chung `allowExternalCamera`, buộc người dùng phải tắt khóa ghim camera hoặc gặp lỗi `TrustFailure.deviceChanged`.
- **Thiết kế kỹ thuật:**
  - **`Sources/GazeCore/TrustedCameraProfile.swift`** *(mới)*: Lưu danh sách camera phần cứng được chủ máy phê duyệt tường minh (xác thực qua Touch ID/mật khẩu khi thêm), mỗi mục ghi rõ `uniqueID`, `localizedName`, `transportType` (chỉ chấp nhận `'bltn'` và `'usb '`), `modelID` (chứa USB Vendor ID / Product ID của Apple AVFoundation), và mức ưu tiên.
  - **`Sources/GazeRecognition/FaceEnrollment.swift`**: Cho phép mỗi khuôn mặt lưu thêm tập bản in phụ hoặc gắn nhãn `cameraID` theo từng camera trong danh sách tin cậy (vì cảm biến webcam rời có góc đặt lệch và dải màu khác camera tích hợp).
  - **`Sources/GazeCamera/CameraDevice.swift`**: Nâng cấp `trusted(...)` thành `resolveTrustedCamera(allowedProfiles:lidClosed:)` — ưu tiên camera tích hợp khi mở nắp, tự động chuyển sang webcam USB đã ghim khi gập nắp (hoặc khi camera tích hợp bị che/không khả dụng). **Giữ nguyên nguyên tắc từ chối tuyệt đối** mọi thiết bị CoreMediaIO ảo (OBS), thiết bị không nằm trong danh sách đã ghim, và Continuity Camera.
  - **Cảnh báo ranh giới bảo mật:** Giao diện Settings ghi rõ webcam USB rời dễ bị thay thế vật lý hơn camera hàn trên bo mạch, đồng thời **mặc định chỉ dùng camera tích hợp cho các tác vụ nhạy cảm cao nhất như Passkeys / Website Passwords** (giữ đúng ràng buộc hiện hành trong [PasskeyFaceVerifier.swift](../Sources/GazePasskeys/PasskeyFaceVerifier.swift) và README).
- **Kiểm thử & nghiệm thu:**
  - Unit test trong `Tests/GazeCameraTests` kiểm thử đầy đủ ma trận: mở nắp / gập nắp, cắm webcam USB đã ghim vs webcam USB lạ (phải từ chối), cài OBS Virtual Camera (phải từ chối), đổi cổng USB thay đổi `uniqueID` (fail-closed và báo rõ lý do).

---

### 5.7. Phác thảo kiến trúc cho các tính năng Tier 2 (F5, F6, F7)

#### F5 — Gaze SSH Agent & Git Signing Approval
- **Cơ chế hoạt động:** Tái sử dụng đúng mô hình bảo mật đã kiểm chứng trong [SudoApproval.swift](../Sources/GazeSecurity/SudoApproval.swift):
  - **Nhánh nhanh (Phase 3A — `gaze-askpass`):** Cung cấp binary trợ giúp `SSH_ASKPASS` và `pinentry-gaze` (cho GPG) giao tiếp qua Unix domain socket (`~/Library/Application Support/Gaze/askpass.sock`, quyền `0700`, xác minh UID & tiến trình gọi như `sudo.sock`). Gaze mở mật khẩu khóa đã lưu trong `SecureVault` chỉ sau khi hiển thị đích kết nối (tên host / thao tác ký Git) trên [ApprovalDetailsPanel.swift](../Sources/GazeLockScreen/ApprovalDetailsPanel.swift) và người dùng nhìn camera + gật đầu.
  - **Nhánh cao cấp (Phase 3B — Secure Enclave `ssh-agent` kiểu Secretive):** Tạo cặp khóa ECDSA P-256 (`ecdsa-sha2-nistp256`) ngay trong Secure Enclave (không thể trích xuất), lắng nghe `SSH_AUTH_SOCK` tại socket của Gaze, áp dụng *cửa sổ tin cậy ngắn tùy chọn* (tương tự 1Password SSH Agent, vd: 0 giây mặc định hoặc tối đa 5 phút trong một phiên đẩy code), yêu cầu `FaceApprovalCheck` (hoặc tùy chọn Touch ID dự phòng) mỗi lần ký.
- **Giá trị chiến lược:** Tạo điểm bùng nổ lan truyền trong cộng đồng lập trình viên macOS (đối tượng cốt lõi sử dụng GitHub DMG & Homebrew Cask của Gaze).

#### F6 — Security Incident Center, Cảnh báo từ xa Zero-Cloud & Giám sát mở nắp máy
- **Cơ chế hoạt động:**
  - Hợp nhất các sự kiện bất thường vào một dòng thời gian bảo mật duy nhất trong Settings: mở khóa màn hình thất bại / giả mạo (`LockWatcher`), mở App Lock thất bại (`AppLockRecognizer`), từ chối duyệt `sudo`/Admin, và sự kiện **mở nắp MacBook không có mở khóa hợp lệ trong vòng N giây** (`LidOpenWatcher` qua IOKit `AppleClamshellState` + `NSWorkspace.didWakeNotification` — kế thừa tinh thần *Objective-See DoNotDisturb* cho macOS 26 Apple Silicon).
  - **Zero-Cloud Remote Alerting:** Cho phép người dùng tự cấu hình webhook HTTPS cá nhân (hỗ trợ mẫu dựng sẵn cho **ntfy.sh / self-hosted ntfy**, **Pushover**, **Telegram Bot API**, hoặc **Custom JSON Webhook**). Lưu token webhook trong `SecureVault`/Keychain. Mặc định chỉ gửi siêu dữ liệu (thời gian, loại sự kiện, tên máy); gửi kèm ảnh kẻ xâm nhập là tùy chọn opt-in tách biệt kèm cảnh báo rõ về quyền riêng tư bên thứ ba. Tuyệt đối **không có máy chủ trung gian của Gaze**.

#### F7 — Presence Workflow Actions (Tiện nghi hàng ngày quanh vòng đời hiện diện)
- **Tự dừng Media khi Walk-Away Lock (và tùy chọn phát tiếp khi mở khóa):**
  - Do macOS 15.4+ đã khóa quyền đọc `MediaRemote` với ứng dụng bên thứ ba, Gaze **không** dùng private API đọc metadata `Now Playing`. Thay vào đó, triển khai adapter sạch qua Apple Events / ScriptingBridge có chọn lọc (opt-in theo từng ứng dụng: Apple Music, Spotify, Safari/Chrome tab đang phát) hoặc gửi lệnh tạm dừng an toàn khi `PresenceWatcher` kích hoạt `ScreenLock.now()`.
- **Look-Away Dim & Reading Keep-Awake (tùy chọn):**
  - Kết hợp nhẹ với chế độ *Onlooker / Presence*: nếu người dùng đang ngồi đọc tài liệu lâu không động chuột nhưng camera xác nhận mắt/mặt vẫn hướng màn hình, gia hạn nhẹ `IOPMAssertion` chống tối màn hình; ngược lại, nếu quay mặt đi > N giây trước khi khóa hẳn, giảm mượt độ sáng màn hình (hoặc phủ lớp tối nhẹ) để vừa tiết kiệm pin vừa che nội dung.
- **Local Automation Hooks (kiểu BLEUnlock):**
  - Cho phép gắn Shortcuts (ưu tiên chạy qua `AppIntents` / `shortcuts run`) khi xảy ra các sự kiện `onFaceUnlock`, `onWalkAwayLock`, `onOnlookerDetected` — an toàn hơn nhiều so với việc chạy shell script tùy ý bằng quyền root.

---

## 6. Lộ trình triển khai đồng bộ với kế hoạch hiện hành

Lộ trình dưới đây được thiết kế để **không xung đột** với các mốc bàn giao đang chạy trong [gaze-handover-roadmap-vi.md](gaze-handover-roadmap-vi.md) (P0 Chrome → P1 Edge & Safari provisioning → P2 1Password/Bitwarden).

```mermaid
flowchart LR
    P0["Giai đoạn 0 (2–3 tuần)\nChốt P0–P1 Password Fill + F0 Mô hình Mở"] --> P1["Giai đoạn 1 (3–4 tuần)\nF1 Onlooker Guard + F2 Focus/Control Center + F4 Đa Camera"]
    P1 --> P2["Giai đoạn 2 (3–4 tuần)\nF3 App Lock v2 + F6 Incident Center & Zero-Cloud Alerts"]
    P2 --> P3["Giai đoạn 3 (4–6 tuần)\nF5 Gaze SSH Agent + F7 Presence Actions & Media Pause"]
```

### Bảng kế hoạch từng giai đoạn và tiêu chí nghiệm thu

| Giai đoạn | Hạng mục cụ thể | Sản phẩm bàn giao (Deliverables) | Tiêu chí nghiệm thu (Exit Criteria) |
| --- | --- | --- | --- |
| **Giai đoạn 0 — Nền tảng & Dọn đường (2–3 tuần)** | 1. Hoàn tất nghiệm thu P0 Chrome & P1 Edge của [gaze-handover-roadmap-vi.md](gaze-handover-roadmap-vi.md).<br/>2. **F0:** Đánh giá thực nghiệm `AuraFace-v1` (Apache 2.0) vs `EdgeFace` (BSD-3-Clause) trên Core ML fp16; chuẩn hóa `ModelDescriptor` và luồng migration trong `FaceEnrollmentStore`. | Báo cáo đo FAR/FRR/latency trên Apple Silicon; PR trừu tượng hóa `FaceEmbedder`; bản DMG thử nghiệm không còn phụ thuộc trọng số phi thương mại. | FAR `< 0.1%`, FRR `< 3%`, độ trễ p95 `< 15 ms`; toàn bộ `./Tests/run.sh` xanh; người dùng nâng cấp từ `w600k_r50` nhận thông báo đăng ký lại rõ ràng, không hỏng vault. |
| **Giai đoạn 1 — Khác biệt hóa cốt lõi & macOS 26 (3–4 tuần)** | 1. **F1:** `OnlookerGuard` 2 tầng + `PrivacyVeilOverlay` + `Trusted Bystanders` + Notch alert.<br/>2. **F2:** `SetFocusFilterIntent` + 5 `AppIntents` mới + `GazeControls.appex` (`ControlWidget`).<br/>3. **F4:** `TrustedCameraProfile` cho Built-in + Studio Display / USB-C webcam đã ghim. | Bản phát hành **Gaze 0.21.0** có chế độ *Public / Café Privacy Guard*, tích hợp Focus Mode / Control Center macOS 26 và hỗ trợ đa camera bàn làm việc. | CPU tầng 1 của Onlooker Guard `< 3%`; người đi lướt ngang `< 0.5s` không báo giả; người đã đăng ký không kích hoạt làm mờ; tự chuyển camera khi đóng/mở nắp máy; camera ảo (OBS) bị từ chối 100%. |
| **Giai đoạn 2 — Chiều sâu Bảo mật Ứng dụng & Vật lý (3–4 tuần)** | 1. **F3:** Nâng cấp `AppLockStore` (quy tắc theo app, phân quyền `allowedFaceIDs`, lịch trình), nối `AppLockRecognizer` vào `UnlockAttemptLog`/`IntruderNotice`, khóa URL tùy chọn qua `BrowserExtension`.<br/>2. **F6:** `LidOpenWatcher`, giao diện Security Incident Center và `RemoteAlertDispatcher` (ntfy / Pushover / Telegram / Webhook). | Bản phát hành **Gaze 0.22.0** với App Lock v2 và hệ thống cảnh báo xâm nhập vật lý tự chủ (không cloud). | Mở sai App Lock sinh bản ghi + ảnh mã hóa đúng chính sách 30 ngày; khuôn mặt phụ không mở được app giới hạn chủ máy; mở nắp máy không mở khóa trong ngưỡng thời gian gửi cảnh báo webhook thành công; mất mạng không làm treo UI và tự hủy an toàn. |
| **Giai đoạn 3 — Hệ sinh thái Developer & Tiện nghi Hiện diện (4–6 tuần)** | 1. **F5:** `gaze-askpass` (`SSH_ASKPASS` / `pinentry-gaze`) tiến tới Secure Enclave `ssh-agent` (`SSH_AUTH_SOCK`).<br/>2. **F7:** Tự dừng phát nhạc/video an toàn trên macOS 26 khi khóa rời máy, Look-Away Dim / Reading Keep-Awake tùy chọn, và Shortcuts event hooks.<br/>3. Tiếp tục nghiệm thu P1 Safari Passkeys & P2 Desktop Vault khi có Apple Developer provisioning phù hợp. | Bản phát hành **Gaze 0.23.0** hướng tới lập trình viên chuyên nghiệp và người dùng đa ngữ cảnh. | Ký SSH / Git commit thành công qua khuôn mặt + gật đầu trên màn hình rời/clamshell, xác minh PID tiến trình gọi trước khi ký; dừng media không gọi private `MediaRemote` metadata API; toàn bộ bài test Swift + JS + `Tools/Release/verify.sh` đạt. |

---

## 7. Quản trị rủi ro kỹ thuật và pháp lý

| Rủi ro | Mức độ | Tác động | Biện pháp giảm thiểu |
| --- | :---: | --- | --- |
| **Độ chính xác của mô hình giấy phép mở (F0) thấp hơn `w600k_r50` trong điều kiện tối/đeo kính** | Cao | Tăng tỷ lệ từ chối sai (FRR) hoặc chấp nhận sai (FAR). | Đo chuẩn đồng thời cả `AuraFace-v1` (512-d) và `EdgeFace-base/s` trước khi chọn; tinh chỉnh ngưỡng cosine + giữ nguyên lớp bảo vệ đa mẫu (`prints` + `learnedPrints`), `AntiSpoofGate` và thử thách chuyển động. |
| **Phản ứng tiêu cực của người dùng với đèn LED xanh camera và hao pin khi bật Onlooker Guard (F1)** | Cao | Người dùng tắt tính năng hoặc nghi ngờ quyền riêng tư. | Mặc định tắt; dùng lấy mẫu 1–2 FPS bằng Vision trước khi gọi Core ML; tự tắt khi pin thấp hoặc khi có cuộc gọi video; nhấn mạnh mô hình bật theo ngữ cảnh qua Focus Filter & Control Center. |
| **Thay đổi không báo trước của SkyLight SPI trên các bản cập nhật macOS 26.x / 27** | Trung bình | Mất giao diện Notch trên màn hình khóa. | Không phụ thuộc vào SkyLight cho các tính năng desktop mới (`AppLockShield`, `PrivacyVeilOverlay`, `NotchCapsule` khi đã đăng nhập dùng `NSWindow` công khai); giữ nguyên cơ chế fail-closed hiện có trong [LockScreenSpace.swift](../Sources/GazeLockScreen/LockScreenSpace.swift). |
| **Lỗi đăng ký/cache `ControlWidget` hoặc yêu cầu provisioning khi thêm `GazeControls.appex` (F2)** | Trung bình | Widget Control Center không hiện trên bản DMG ký ad-hoc. | Kiểm chứng sớm bằng nguyên mẫu độc lập với bản build `build.sh` ad-hoc; tách các `AppIntents` và `SetFocusFilterIntent` ngay trong app chính `GazeEntry` để luôn chạy ổn định kể cả khi extension chưa được provision. |
| **Lộ ảnh kẻ xâm nhập hoặc token webhook (F6)** | Trung bình | Rủi ro quyền riêng tư nếu gửi nhầm dữ liệu ra ngoài. | Không gửi ảnh theo mặc định (chỉ gửi text metadata); ép buộc HTTPS (từ chối HTTP trừ localhost thử nghiệm); lưu webhook URL/token trong `SecureVault`/Keychain và yêu cầu `BiometricGate` khi xem/sửa cấu hình. |
| **Giới hạn an toàn của `ssh-agent` / `SSH_ASKPASS` (F5)** | Cao | Lộ khóa hoặc bị tiến trình độc hại đánh cắp chữ ký. | Tái sử dụng quy trình xác minh peer socket chặt chẽ từ [SudoApproval.swift](../Sources/GazeSecurity/SudoApproval.swift) (kiểm tra UID, đường dẫn nhị phân ký hợp lệ, hiển thị đích rõ ràng trên màn hình và yêu cầu gật đầu cho mỗi phiên ký). |

---

## 8. Tài liệu và nguồn tham chiếu

### Tài liệu nội bộ dự án Gaze
- [README.md](../README.md) — Tổng quan kiến trúc và tính năng phát hành `v0.20.0`
- [NOTICE.md](../NOTICE.md) — Lịch sử ý tưởng (Glance, Atoll, SkyLight, MediaPipe Iris) và trạng thái bản quyền mô hình
- [docs/licensing/insightface.md](licensing/insightface.md) — Báo cáo bằng chứng pháp lý cho trọng số `FaceEmbedding.mlmodelc`
- [docs/gaze-handover-roadmap-vi.md](gaze-handover-roadmap-vi.md) — Kế hoạch nghiệm thu P0–P2 cho Password Fill & Passkeys
- [docs/passkeys-face-feasibility-vi.md](passkeys-face-feasibility-vi.md) và [docs/password-fill-implementation-vi.md](password-fill-implementation-vi.md) — Nền tảng thiết kế hiện tại cho Passkeys, Chromium extension và Desktop Vault

### Nguồn đối chiếu bên ngoài (ứng dụng & nền tảng)
- **Mở khóa khuôn mặt:** Sapphire ([sapphire-app.tech](https://sapphire-app.tech/), [github.com/cshariq/Sapphire](https://github.com/cshariq/Sapphire)), Glance ([github.com/jonnyoo/glance](https://github.com/jonnyoo/glance)), Howdy ([github.com/boltgolt/howdy](https://github.com/boltgolt/howdy))
- **Chống nhìn trộm & Cảm biến hiện diện:** EyesOff ([eyesoff.app](https://www.eyesoff.app/)), Windows 11 Presence Sensing & Onlooker Detection ([Microsoft Learn](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/sensors-presence-sensing)), Dell Optimizer Presence Detection ([Dell Support](https://www.dell.com/support/))
- **Mở khóa cận cảnh & Tự động hóa:** BLEUnlock ([github.com/ts1/BLEUnlock](https://github.com/ts1/BLEUnlock)), Near Lock ([nearlock.me](https://nearlock.me/))
- **App Lock & Bảo mật vật lý:** Cisdem AppCrypt ([cisdem.com/appcrypt-mac.html](https://www.cisdem.com/appcrypt-mac.html)), Objective-See DoNotDisturb & OverSight ([objective-see.org](https://objective-see.org/products.html))
- **Sinh trắc học Developer:** Secretive ([github.com/maxgoedjen/secretive](https://github.com/maxgoedjen/secretive)), 1Password SSH Agent ([developer.1password.com/docs/ssh/](https://developer.1password.com/docs/ssh/))
- **Mô hình nhận diện giấy phép mở:** AuraFace-v1 ([huggingface.co/fal/AuraFace-v1](https://huggingface.co/fal/AuraFace-v1) — Apache 2.0), EdgeFace ([github.com/otroshi/edgeface](https://github.com/otroshi/edgeface) — BSD-3-Clause), OpenCV Zoo SFace ([github.com/opencv/opencv_zoo](https://github.com/opencv/opencv_zoo) — Apache 2.0)
- **Tài liệu nền tảng Apple:** `AppIntents` / `SetFocusFilterIntent` ([Apple Developer](https://developer.apple.com/documentation/appintents/setfocusfilterintent)), `WidgetKit` `ControlWidget` ([Apple Developer](https://developer.apple.com/documentation/widgetkit/controlwidget)), `AVCaptureDevice` / Continuity Camera ([Apple Developer](https://developer.apple.com/documentation/avfoundation/avcapturedevice))
