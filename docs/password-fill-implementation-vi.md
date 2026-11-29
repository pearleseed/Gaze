# Triển khai điền mật khẩu bằng khuôn mặt trong Gaze

## Mục tiêu và phạm vi

- Kích hoạt lưu và dùng thông tin website trên bản Gaze macOS thông thường. Giữ tích hợp AutoFill hệ thống cho Safari và các host hỗ trợ khi có provisioning hợp lệ.
- Thêm tiện ích Chrome/Edge theo Manifest V3 với quyền trên tab hiện hành và Native Messaging. Chọn tài khoản theo origin HTTPS, xác minh mặt trong Gaze, trả kết quả đúng document và điền vào biểu mẫu đăng nhập. Không gửi biểu mẫu tự động.
- Hỗ trợ yêu cầu chủ động điền mật khẩu kho của 1Password và Bitwarden vào trường bảo mật có thể ghi của ứng dụng desktop. Nhận diện bằng bundle ID và chữ ký tiến trình, kiểm tra lại cửa sổ và focus sau xác minh.
- Apple Passwords mở kho qua xác thực hệ thống. Tài liệu của Apple không cung cấp API bên thứ ba để thay điều kiện xác thực đó bằng nhận diện của Gaze. Có thể dùng Passwords và Gaze cùng lúc như các nguồn AutoFill website trên cấu hình hệ thống tương thích.

## Các bước thực hiện

1. Dùng kho `SecureVault` hiện có cho bản thường. Chỉ trả metadata khi liệt kê. Gắn mỗi tài khoản và kho ứng dụng với hồ sơ khuôn mặt và revision. Thay đổi hoặc thu hồi hồ sơ phải làm yêu cầu cũ hết hiệu lực. Giữ kho AutoFill có entitlement cho bản pilot đã ký, và tránh tự di chuyển bí mật giữa hai kho.
2. Gói tiện ích browser cùng app. Từ Settings, cài manifest Native Messaging cho từng browser theo yêu cầu người dùng. Chrome/Edge gọi Gaze bằng stdin/stdout trong tiến trình tách biệt. Giới hạn origin extension, chữ ký browser và kích thước thông điệp. Gaze hiển thị đích trước khi quét. Đọc mật khẩu sau khi xác minh đúng khuôn mặt.
3. Tiện ích chụp URL và document chính của tab, lọc tài khoản. Khi Gaze trả kết quả, kiểm tra lại tab đang hoạt động, ID document và HTTPS origin. Chỉ điền biểu mẫu đăng nhập có một trường mật khẩu phù hợp, không dùng iframe, biểu mẫu đổi mật khẩu hoặc action khác origin.
4. Tách màn hình cài mật khẩu kho khỏi danh sách website. Thêm lối điền thủ công bằng phím tắt khi trường mật khẩu đã được chọn. Kiểm tra phiên đăng nhập, PID, ứng dụng ký hợp lệ, cửa sổ, element và trạng thái settable. Trả lỗi nếu chỗ nhập do hệ thống bảo vệ hoặc app từ chối Accessibility. Không dùng clipboard hay giả lập phím cho các kho.
5. Chạy kiểm thử Swift và JavaScript cho khung message, origin, trường điền, xác minh profile, build app, bundle resources và kiểm thử thủ công từng app khả dụng. Ghi riêng hành vi đã chạy trên máy, điều kiện ký và các tổ hợp chưa kiểm thử.

Nguồn nền tảng gồm [Chrome Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging), [Apple Credential Provider](https://developer.apple.com/documentation/authenticationservices/ascredentialproviderviewcontroller), [Apple AXUIElement](https://developer.apple.com/documentation/applicationservices/axuielement_h), [1Password Unlock](https://support.1password.com/unlock-auto-lock/) và [Bitwarden Biometrics](https://bitwarden.com/help/biometrics/).

## Báo cáo triển khai

Cập nhật ngày 27/11/2026 trên nhánh `codex/gaze-passkeys`. Trước thay đổi này, Gaze đã có mã Credential Provider cho Passkeys và mật khẩu website qua AutoFill của macOS. Bản đó cần entitlement và provisioning để Safari có thể dùng. Bản thông thường chưa có tiện ích Chrome/Edge để lấy mật khẩu website từ Gaze. Màn hình gán mật khẩu riêng và luồng điền vào 1Password hoặc Bitwarden cũng chưa có.

| Đích | Phần đã triển khai | Trạng thái sử dụng |
| --- | --- | --- |
| Google Chrome | Tiện ích Manifest V3, Native Messaging, chọn tài khoản theo website và điền biểu mẫu sau khi xác minh khuôn mặt | Đã chạy kiểm thử Chrome thật với Native Messaging và dữ liệu giả. Kiểm thử từ quét mặt đến điền tài khoản thật còn cần thực hiện. |
| Microsoft Edge | Cùng tiện ích Chromium và host, có cấu hình kết nối riêng cho Edge Stable | Đã đóng gói. Cần kiểm thử trên Edge Desktop vì máy này chưa cài Edge. |
| Safari và các host AutoFill của macOS | Credential Provider xác minh khuôn mặt, trả mật khẩu qua AuthenticationServices | Build pilot thành công. Kiểm thử Safari cần profile AutoFill hợp lệ cho app và extension. Apple Developer team hiện tại đã bị từ chối khi Xcode yêu cầu tạo profile. |
| 1Password Desktop | Lưu mật khẩu gán theo khuôn mặt và điền theo phím tắt vào ô bảo mật được chọn | Cần kiểm thử trên app thật. Kết quả phụ thuộc vào việc bản 1Password đang dùng cho phép ghi trường đó qua Accessibility. |
| Bitwarden Desktop | Cùng luồng desktop, với mật khẩu, hồ sơ khuôn mặt và chữ ký đích riêng | Cần kiểm thử trên app thật. Kết quả phụ thuộc vào Accessibility của phiên bản đang dùng. |
| Apple Passwords | Hiển thị cách mở kho bằng xác thực macOS. Các mục website của Gaze có thể được chọn qua Credential Provider trên cấu hình hệ thống có provisioning | Apple Passwords mở kho bằng Touch ID hoặc mật khẩu tài khoản Mac. Gaze có kho website riêng. |

Tài liệu đối chiếu cho hai giới hạn trên gồm hướng dẫn [mở Apple Passwords](https://support.apple.com/en-gb/105115), [AutoFill Credential Provider của Apple](https://developer.apple.com/documentation/authenticationservices/ascredentialproviderviewcontroller), [mở khóa 1Password](https://support.1password.com/unlock-auto-lock/) và [sinh trắc học của Bitwarden](https://bitwarden.com/help/biometrics/).

### Cách dùng Chrome và Edge

1. Mở bản Gaze đã build trong worktree. Trong **Settings → Security → Website Passwords**, chọn **Add Website…**, nhập hostname đăng nhập, tên tài khoản và mật khẩu, rồi chọn khuôn mặt đã đăng ký bằng camera tích hợp. Xác thực chủ Mac để lưu. Có thể gán các tài khoản khác nhau trên cùng hostname cho các khuôn mặt khác nhau.
2. Trong **Browser Connection**, bấm **Connect** cho Chrome hoặc Edge và xác thực chủ Mac. Ở hàng **Browser Extension**, bấm **Reveal in Finder**. Mở `chrome://extensions` hoặc `edge://extensions`, bật **Developer mode**, chọn **Load unpacked**, rồi chọn thư mục `BrowserExtension` trong bundle Gaze. Dùng thiết lập browser mặc định để tìm host ở thư mục mà Gaze đã đăng ký.
3. Mở trang đăng nhập HTTPS. Bấm biểu tượng Gaze, chọn tài khoản và bấm **Scan Face & Fill**. Nhìn camera và gật đầu theo hướng dẫn. Kiểm tra nội dung đã điền rồi tự bấm nút đăng nhập.
4. Chọn **Disconnect** trong Gaze để gỡ manifest host của bản app này. Sau khi di chuyển bundle Gaze, kết nối lại và nạp lại tiện ích từ đường dẫn mới.

Ví dụ, mục được lưu cho `login.example.com` chỉ xuất hiện trên chính hostname đó. Biểu mẫu cần nằm trong document chính, có một ô mật khẩu trống và dùng phương thức POST về cùng origin. Địa chỉ HTTP, cổng tùy chỉnh, iframe, đổi mật khẩu và nhiều ô mật khẩu sẽ bị từ chối. Gửi thông tin vào một website giúp chính website đó đọc được các trường đã điền. Tiện ích pilot được nạp từ bản Gaze đáng tin cậy trên máy. Triển khai rộng cần gói tiện ích có ký, ID phát hành và kênh cập nhật được quản lý.

Chrome tìm manifest cài theo người dùng trong thư mục dữ liệu Chrome. Edge Stable dùng thư mục **Microsoft Edge** cùng cấu trúc. Tham khảo [Chrome Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging) và [Edge Native Messaging](https://learn.microsoft.com/en-us/microsoft-edge/extensions/developer-guide/native-messaging).

### Cách dùng 1Password và Bitwarden

1. Vào **Settings → Security → Desktop Vault Passwords**. Chọn **Add Password…** ở ứng dụng cần dùng, nhập mật khẩu mở kho, chọn khuôn mặt và xác thực chủ Mac để lưu.
2. Bật **Vault Password Shortcut** và cấp Accessibility cho bản Gaze đang chạy trong **System Settings → Privacy & Security → Accessibility**.
3. Chọn ô mật khẩu mở kho đang trống trong 1Password hoặc Bitwarden, nhấn **⌃⌥⌘P**, nhìn camera và gật đầu. Khi thấy ô đã có mật khẩu, tự xác nhận trong ứng dụng.
4. Nếu phiên bản ứng dụng đang dùng không cho Gaze ghi qua Accessibility, Gaze dừng yêu cầu. Có thể dùng cách mở khóa có sẵn của nhà cung cấp.

Gaze lưu bản sao mật khẩu đã nhập bằng kho mã hóa cục bộ. Mỗi nhà cung cấp có một mục riêng. Luồng chỉ dùng API ghi trực tiếp vào trường được chọn. Nó kiểm tra PID, bundle ID, Team ID, cửa sổ, trường đang focus và trạng thái ghi được. Không gửi phím, clipboard hay lệnh submit. Tham khảo [AXUIElement của Apple](https://developer.apple.com/documentation/applicationservices/axuielement_h), [nhận diện chữ ký ứng dụng 1Password](https://support.1password.com/verify-download/) và [cấu hình bản phân phối Bitwarden](https://github.com/bitwarden/clients/blob/main/apps/desktop/electron-builder.json).

### Luồng kỹ thuật

- **Lưu dữ liệu.** `LocalFillStorage` có hai phạm vi website và ứng dụng. Metadata và hồ sơ khuôn mặt vào index mã hóa. Mật khẩu vào bản ghi mã hóa riêng có ID ngẫu nhiên. `SecureVault` dùng AES-GCM và khóa dẫn xuất từ khóa Secure Enclave trên máy. Khi cập nhật mật khẩu, Gaze ghi bí mật mới trước rồi thay index. Index chứa revision ngẫu nhiên. Lệnh cũ hết hiệu lực khi tài khoản đổi, bị xóa hoặc hồ sơ bị thu hồi. Bản pilot dùng vùng Keychain đã provision của Credential Provider cho website. Bản thường và bản pilot có cấu hình website riêng khi đổi kiểu build.
- **Chrome và Edge.** Tiện ích chỉ có `activeTab`, `scripting` và `nativeMessaging`. Mỗi yêu cầu dùng một tiến trình host xác minh chữ ký trình duyệt cha, ID tiện ích và đăng ký hiện tại. Danh sách tài khoản lấy theo hostname và chỉ gồm metadata phù hợp. Tiến trình chỉ đọc mật khẩu sau khi xác minh. Tiện ích kiểm tra lại tab, origin và document ID, sau đó tìm lại biểu mẫu trước khi đưa dữ liệu vào DOM. Ngắt kết nối hoặc đóng popup hủy yêu cầu. Cấu hình một hãng trình duyệt không tự bật cho hãng kia.
- **Xác minh khuôn mặt.** Luồng trực tiếp lấy các mẫu toàn mặt gốc của đúng hồ sơ đã gán, dùng Core ML và camera tích hợp đã ghim, phát hiện giả mạo và yêu cầu động tác gật đầu. Gaze kiểm tra phiên macOS cùng trạng thái đích trước khi giải phóng bí mật. Tắt hoặc xóa khuôn mặt thu hồi hồ sơ liên quan. Bật lại cần gán lại tài khoản để cấp hồ sơ mới.
- **Desktop.** Phím tắt đăng ký khi người dùng bật. Gaze xác minh chữ ký tiến trình đích và giữ tham chiếu đến trường cùng cửa sổ nhận mật khẩu. Bất kỳ thay đổi nào về focus, cửa sổ, phiên đăng nhập hoặc hồ sơ đều có thể làm yêu cầu hết hiệu lực. Với vùng giao diện web nhúng, Gaze chỉ chấp nhận tài nguyên cục bộ trong bundle ứng dụng đã ký.

### Kết quả xác minh

| Kiểm tra | Kết quả |
| --- | --- |
| Build phát hành cục bộ arm64 | `build.sh` tạo `build/password-fill/Gaze.app`. `codesign --verify --deep --strict` xác nhận chữ ký cục bộ và designated requirement. Kiểm tra nội dung bundle cho thấy đủ năm tệp của tiện ích. |
| Build pilot AutoFill | Target app và Credential Provider build với `GAZE_ENABLE_PASSKEYS=YES` và tắt ký. Việc cấp provisioning đã bị Apple từ chối cho team hiện tại. |
| Kiểm thử Swift | 185 ca qua. Chạy hồi quy cho App Settings, Native Messaging, origin website, Passkeys, camera, nhận diện và bảo mật. Loại các ca cài/gỡ sudo cần quyền quản trị khỏi lần chạy này. |
| Kiểm thử JavaScript | 3 ca qua. Kiểm tra origin HTTPS, form đủ điều kiện và điền thông tin giả đúng form. |
| Chrome 158.0.8127.37 | Nạp tiện ích từ chính bundle đã ký vào profile tạm. Tiện ích kết nối được với app Gaze qua Native Messaging. Host từ chối HTTP. Host trả danh sách trống cho hostname HTTPS thử nghiệm chưa có mục. Chạy hàm điền của bundle trên DOM Chromium với dữ liệu giả cho thấy form cùng origin được điền, form khác origin bị chặn và trình duyệt vẫn ở trang đăng nhập. Manifest thử nghiệm được dọn sau khi chạy. |

Có thể chạy lại phần kiểm thử tự động từ thư mục gốc worktree.

```bash
swift test --disable-sandbox --skip 'SudoInstallScriptTests|installUninstallRollbackAndRoutesThroughGaze|privilegedRunnerAskpassRetryCancelAndErrorMapping'
node --test Tests/BrowserExtension/policy.test.mjs
codesign --verify --deep --strict build/password-fill/Gaze.app
```

Xác minh trực tiếp còn lại gồm một tài khoản thử nghiệm đã gán mặt trên Chrome, kiểm tra tương tự trên Edge Stable, và thử thao tác ở ô mở khóa thật của 1Password và Bitwarden. Các ca quan trọng gồm đúng khuôn mặt, sai khuôn mặt, chuyển tab hoặc cửa sổ khi đang quét, thu hồi hồ sơ rồi thử lại. Safari cần ký app và Credential Provider bằng provisioning có entitlement trước khi chạy các ca tương đương trong AutoFill. Bản build cục bộ nằm trong worktree. Bản Gaze đang cài ở `/Applications` vẫn là bản trước lần triển khai này.
