# Gaze — Bàn giao công việc và kế hoạch triển khai

**Ngày tổng hợp** · 29/11/2026

**Worktree** · `codex/gaze-passkeys`

**Mục tiêu** · Đưa luồng xác minh bằng khuôn mặt lên bản thử nghiệm nội bộ có thể cài lại, kiểm thử trên thiết bị và quay về bản trước khi cần.

Mốc kế tiếp là xác minh Chrome từ lúc lưu một tài khoản thử nghiệm và gán khuôn mặt cho tới lúc website nhận thông tin đã điền. Sau mốc này có thể chuẩn bị mở rộng sang Edge. Safari phụ thuộc vào provisioning của Apple. 1Password và Bitwarden cần xác nhận khả năng ghi vào ô mở khóa trên từng bản desktop.

## Công việc đã thực hiện

| Hạng mục | Đã triển khai | Bằng chứng hiện có |
| --- | --- | --- |
| **Passkeys bằng khuôn mặt** | Credential Provider của macOS nhận yêu cầu đăng ký và đăng nhập. Gaze cho chọn khuôn mặt, xác minh bằng camera tích hợp cùng thử thách chuyển động, rồi dùng khóa Secure Enclave theo credential để ký WebAuthn ES256. | Build pilot arm64 chứa extension và model Core ML. Có kiểm thử RP ID, dữ liệu WebAuthn và chữ ký. Safari chưa chạy được bản đã provision. |
| **Mật khẩu website theo khuôn mặt** | Màn hình `Website Passwords` thêm, sửa và xóa tài khoản. Mỗi mục gắn với hostname chính xác và khuôn mặt đã đăng ký. Bản thường dùng kho mã hóa cục bộ. Bản có Credential Provider dùng vùng Keychain của AutoFill. | Có kiểm thử giới hạn hostname, revision tài khoản và thu hồi hồ sơ. Hai kiểu build đang dùng cấu hình website riêng. |
| **Chrome và Edge** | Tiện ích trong bundle Gaze lọc tài khoản theo website. Native Messaging chuyển yêu cầu tới Gaze. Sau xác minh, tiện ích kiểm tra lại tab, origin và document trước khi điền. Người dùng tự bấm đăng nhập. | Chrome thật đã nạp tiện ích và gọi được host. Host từ chối HTTP và trả danh sách trống cho website HTTPS chưa có mục. Kiểm thử DOM bằng dữ liệu giả xác nhận điền đúng form và chặn form khác origin. Edge chưa được thử trực tiếp. |
| **1Password và Bitwarden Desktop** | Màn hình `Desktop Vault Passwords` lưu bản sao mật khẩu mở kho theo ứng dụng và khuôn mặt. Phím `⌃⌥⌘P` yêu cầu xác minh trước khi ghi vào ô bảo mật được chọn qua Accessibility, có kiểm tra chữ ký ứng dụng, cửa sổ và focus. | Mã đã build. Khả năng điền vào ô mở khóa thật chưa được xác nhận cho cả hai ứng dụng. |
| **Apple Passwords** | Màn hình Gaze hướng người dùng tới hộp thoại xác thực của macOS. Gaze quản lý các mục website của mình thông qua kho đã chọn và Credential Provider khi bản ký khả dụng. | Mở kho Apple Passwords theo cơ chế xác thực của macOS. [Hướng dẫn của Apple](https://support.apple.com/en-gb/105115) |

Bản thường đã đóng gói tại `build/password-fill/Gaze.app` và được kiểm tra chữ ký cục bộ. Lần hồi quy ngày 27/11/2026 ghi nhận **185 ca Swift và 3 ca JavaScript qua**. Lần chạy đó bỏ qua nhóm ca cài/gỡ sudo cần quyền quản trị. Chrome dùng profile tạm và dữ liệu giả. Kết quả trên là mốc đã ghi nhận, còn luồng camera và mật khẩu thật chưa được xác minh đầu cuối.

Lần kiểm thử ngày 29/11/2026 cho bản 0.1.16 (build 17) ghi nhận **189 ca Swift và 4 ca JavaScript qua**. Chrome thử lại trên bundle Release bằng dữ liệu giả. Kiểm thử bổ sung xác nhận nút submit không thể dùng GET hoặc đổi origin sau khi ghi đè thiết lập của form. Ca hồi quy bộ đếm xác nhận hai tiến trình không ghi đè số lần thất bại của nhau và vòng lặp khung hình không đọc Keychain. Bảy lần truy vấn danh sách trống qua native host có trung vị 70 ms trên Mac thử nghiệm. Số đo này bao gồm việc khởi chạy host và chưa đo luồng camera.

Bản cài trong `/Applications` không được dùng làm đầu ra build thử. Bundle release nằm trong `build/release/arm64/` và `build/release/x86_64/`.

## Kế hoạch triển khai tiếp theo

Bản thường dùng Native Messaging cho tiện ích Chromium. Bản được provision dùng Credential Provider của macOS. Chrome là mốc kiểm thử đầu tiên vì bản thường đã có build cục bộ và vòng gọi host đã được xác minh. Các mốc bên dưới là thứ tự đề xuất để nghiệm thu.

### P0 — Nghiệm thu Chrome trên Mac thật

- [ ] Ghi nhận commit và các thay đổi của worktree cho bản thử. Build cục bộ, kiểm tra chữ ký và xác nhận đã đóng gói thư mục `BrowserExtension` trước khi cài vào profile Chrome riêng.
- [ ] Tạo hai tài khoản thử nghiệm trên cùng hostname HTTPS có form POST. Gán khuôn mặt cho từng mục qua `Website Passwords`. Kết nối Chrome, chọn một tài khoản và chạy `Scan Face & Fill`. Ghi nhận tài khoản đúng được điền, dữ liệu đúng chỉ xuất hiện ở form đã chọn và nút đăng nhập vẫn do người dùng bấm.
- [ ] Chạy các ca khuôn mặt sai, từ chối camera, đóng popup, khóa Mac, chuyển tab hoặc điều hướng lại cùng hostname khi đang quét. Sửa mật khẩu hoặc thu hồi khuôn mặt khi yêu cầu đang chờ. Mọi yêu cầu lỗi hoặc đã hết hiệu lực phải kết thúc mà form vẫn trống.
- [ ] Khởi động lại Gaze và Chrome rồi lặp lại ca thành công. Thử `Disconnect` và kết nối lại. Ghi phiên bản macOS, Chrome, kiểu ký và kết quả từng ca, dùng tài khoản thử nghiệm đã che thông tin trong bằng chứng.

**Mốc hoàn thành khi** Chrome điền thành công từ camera thật, tất cả ca hủy giữ form trống và kết quả lặp lại được sau khi khởi động lại. Điểm kiểm tra mã nằm ở `Sources/GazeApp/BrowserPasswordConnection.swift`, `Sources/GazePasskeys/LocalFillStorage.swift`, `BrowserExtension/popup.mjs` và `BrowserExtension/fill.mjs`.

### P1 — Tái lập trên Edge và chuẩn hóa bản pilot

- [ ] Lặp lại ma trận Chrome trên Edge Stable bằng cấu hình kết nối riêng. Kiểm tra mỗi browser vẫn hoạt động khi ngắt kết nối browser còn lại.
- [ ] Kiểm tra cài mới, cập nhật đúng thư mục bundle, gỡ tiện ích, ngắt kết nối và quay về bundle trước trên profile thử. Ghi rõ cách nhận biết bản thường và bản có Credential Provider trong hướng dẫn cài đặt, vì hai kiểu build dùng kho website khác nhau.
- [ ] Chọn kênh phân phối tiện ích có ký trước khi mở rộng đối tượng dùng thử. Xác minh ID tiện ích của gói phân phối khớp danh sách cho phép của native host. Thử nâng cấp để chắc rằng bản đang cài vẫn gọi đúng host.

**Mốc hoàn thành khi** có bundle nhận diện được phiên bản, hướng dẫn cài/gỡ và kết quả chạy Chrome/Edge riêng. Chỉ ghi Chrome hoặc Edge là tương thích khi đã qua ma trận của đúng trình duyệt đó.

### P1 song song — Hoàn thành provisioning và nghiệm thu Safari

- [ ] Dùng Apple Developer team có capability **AutoFill Credential Provider**. Cấp profile cho app `com.pearleseed.Gaze` và extension `com.pearleseed.Gaze.PasskeyProvider`, dùng cùng App Identifier Prefix cho nhóm Keychain. Xác nhận profile Finder extension nếu cấu hình ký của scheme yêu cầu.
- [ ] Build có `GAZE_ENABLE_PASSKEYS=YES`. Kiểm tra app và extension có chữ ký cùng entitlement phù hợp. Bật Gaze trong macOS AutoFill và xác nhận Safari thực sự hiển thị Gaze trong hộp thoại chọn credential.
- [ ] Tại RP thử nghiệm, tạo passkey, đăng xuất và đăng nhập lại bằng khuôn mặt. Xác minh RP ID, challenge, chữ ký và cờ `UP`/`UV` ở RP. Kiểm tra sau khi mở lại Safari, khi xóa credential, khi từ chối camera và khi thu hồi khuôn mặt. Chạy thêm một ca điền mật khẩu website qua AutoFill trên cùng bản đã ký.
- [ ] Ghi kết quả kiểm tra chống giả mạo trên thiết bị trước khi đưa luồng này vào pilot với dữ liệu thực. Dùng tài khoản thử nghiệm có phương thức khôi phục dự phòng vì credential được giữ trên một Mac.

**Mốc hoàn thành khi** bản đã provision tạo được passkey, đăng nhập được bằng passkey và điền được mật khẩu website trong Safari qua Gaze. Lần xin profile trước đã bị Apple từ chối với team lúc đó, nên mốc này phụ thuộc vào việc có team và profile phù hợp. Các bước ký và kiểm tra nằm trong [kế hoạch Passkeys](passkeys-implementation-vi.md).

### P2 — Nghiệm thu riêng 1Password và Bitwarden

- [ ] Trên từng app desktop chính thức, ghi phiên bản và kênh cài đặt. Dùng kho thử nghiệm, lưu mật khẩu trong Gaze, bật phím tắt và cấp Accessibility. Kiểm tra ô mở khóa trống có nhận giá trị sau khi người dùng quét mặt.
- [ ] Lặp lại khi ô đã có nội dung, chuyển focus hoặc đổi cửa sổ trong lúc quét, thiếu quyền Accessibility và bản ghi vừa bị thu hồi. Chỉ ô trống đã chọn trong app đúng chữ ký được phép nhận mật khẩu.
- [ ] Ghi kết quả tương thích theo từng app và phiên bản. Với bản vendor không cho ghi ô mở khóa, ghi rõ cách mở kho do vendor cung cấp và giữ luồng Gaze ở trạng thái chưa hỗ trợ cho bản đó.

**Mốc hoàn thành khi** luồng mở kho thật đã được xác minh độc lập cho từng ứng dụng. Màn hình Apple Passwords tiếp tục hướng người dùng tới xác thực macOS. Điểm kiểm tra mã nằm ở `Sources/GazeApp/VaultPasswordFill.swift`, `Sources/GazeApp/AppFillTargets.swift` và `Sources/GazeApp/Settings/SettingsPasswordConnections.swift`.

### Phát hành và quay lui

- [ ] Chạy lại các ca Swift và JavaScript bên dưới cho đúng bản dự kiến giao. Ghi nguồn build, phiên bản, chữ ký, phiên bản nền tảng và kết quả từng luồng vào báo cáo nghiệm thu.
- [ ] Trước khi thay bản đang dùng, kiểm tra khả năng quay về bundle trước trên profile thử. Dùng `Disconnect` hoặc gỡ tiện ích để dừng luồng browser. Có thể tắt phím tắt desktop trong Gaze và tắt Credential Provider trong macOS AutoFill nếu pilot có Safari.
- [ ] Giao bản pilot theo từng mốc đã qua. Ghi riêng trạng thái xác minh của Chrome, Edge, Safari, 1Password và Bitwarden để hướng dẫn cài đặt phản ánh đúng phạm vi của bản phát hành.

Lệnh đối chiếu mốc kiểm thử trước, chạy từ gốc worktree sau khi tạo lại bundle thử.

```bash
swift test --disable-sandbox --scratch-path "$PWD/build/SwiftPM-release-tests"
node --test Tests/BrowserExtension/policy.test.mjs
GAZE_ARCHS=arm64 bash Tools/Release/verify.sh
GAZE_ARCHS=x86_64 bash Tools/Release/verify.sh
```

## Hồ sơ tham chiếu

- [Nghiên cứu khả thi Passkeys bằng khuôn mặt](passkeys-face-feasibility-vi.md)
- [Thiết kế và quy trình ký Passkeys](passkeys-implementation-vi.md)
- [Thiết kế AutoFill mật khẩu website theo khuôn mặt](website-password-autofill-vi.md)
- [Triển khai, cài đặt và kết quả kiểm thử điền mật khẩu](password-fill-implementation-vi.md)
