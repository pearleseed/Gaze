# Kế hoạch gán mật khẩu website cho khuôn mặt trong Gaze

**Mục tiêu** · Trong **Settings → Security → Website Passwords**, thêm website, tên tài khoản, mật khẩu và khuôn mặt được phép dùng. Khi người dùng chọn Gaze từ AutoFill của website, Gaze lọc theo host, xác minh khuôn mặt của tài khoản được chọn, rồi trả mật khẩu cho macOS để điền.

**Phạm vi** · Dùng chung Credential Provider của bản pilot macOS. Với một tài khoản đúng host, Gaze chọn sẵn. Với nhiều tài khoản, hiển thị danh sách theo tên đăng nhập. Một khuôn mặt có thể được gán cho nhiều website. Hộp thoại yêu cầu nút **Scan Face** trước khi mở camera. Safari/macOS chịu trách nhiệm điền vào biểu mẫu.

## Kế hoạch triển khai

1. **Chuẩn hóa website.** Lưu hostname DNS chữ thường của URL HTTPS hoặc hostname đã nhập. Từ chối URL có userinfo, cổng khác 443 hoặc hostname không hợp lệ. Khi điền, yêu cầu định danh website cụ thể nhất từ macOS là URL HTTPS hợp lệ. So sánh chính xác hostname, kể cả `www` và các tên miền con. Từ chối định danh trống, định danh ứng dụng, HTTP và danh sách ưu tiên chỉ chứa domain. Không chọn host cha nếu host cụ thể không có mật khẩu. [Apple về định danh dịch vụ AutoFill](https://developer.apple.com/documentation/authenticationservices/ascredentialproviderviewcontroller/preparecredentiallist(for:))
2. **Lưu credential và liên kết sinh trắc học.** Dùng dịch vụ Keychain riêng trong nhóm truy cập chung hiện có. Mỗi tài khoản có ID ổn định và revision mới sau mỗi lần sửa. Đặt mật khẩu ở `kSecValueData`, đặt host, tên đăng nhập, ID khuôn mặt và ID hồ sơ ở metadata. Danh sách chỉ đọc metadata. Lưu riêng bản sao mẫu nhận diện gốc của các khuôn mặt đã gán, ghim camera. Nếu tắt hoặc xóa mặt, xóa hồ sơ tương ứng để mọi mật khẩu gắn với hồ sơ đó ngừng điền. Có thể xác minh quyền sở hữu Mac để gán lại cho một khuôn mặt đang hoạt động. [Apple về Keychain trên macOS](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)
3. **Giao diện quản lý.** Dùng các thành phần Settings của Gaze. Mỗi hàng có website, tên đăng nhập và tên khuôn mặt. Có trạng thái khi cần gán lại, tìm theo website hoặc tài khoản, và thêm/sửa/xóa. Form có `SecureField`. Khi sửa cùng website và tên đăng nhập, để trống mật khẩu để giữ giá trị đang lưu. Nếu đổi website hoặc tên đăng nhập, nhập lại mật khẩu. Các thao tác sửa kho yêu cầu xác minh quyền sở hữu Mac. Hiện hướng dẫn kích hoạt nếu bản build thiếu quyền AutoFill.
4. **Nối AutoFill.** Dùng danh sách credential mà macOS yêu cầu để lọc website và mở phiên xác minh riêng cho tài khoản đã chọn. Hỗ trợ danh sách kết hợp với passkeys khi macOS chuyển cả hai loại yêu cầu. Không đăng ký mật khẩu làm gợi ý trực tiếp vì yêu cầu direct-selection chỉ chứa identity và thiếu URL độc lập của trang đang mở. Dùng phiên xác minh camera hiện có, đối chiếu lại revision, profile và phiên sau lúc quét rồi mới lấy mật khẩu. Không ghi mật khẩu vào clipboard/log, không giả lập gõ phím và không submit form. [Apple về yêu cầu mật khẩu](https://developer.apple.com/documentation/authenticationservices/aspasswordcredentialrequest) · [Apple về hoàn tất AutoFill](https://developer.apple.com/documentation/authenticationservices/ascredentialproviderextensioncontext/completerequest(withselectedcredential:completionhandler:))
5. **Kiểm chứng.** Chạy test cho host chính xác, nhiều tài khoản, HTTP, sai origin và profile đã thu hồi. Build cả host và extension. Với profile ký phù hợp, thử trên hai website HTTPS, hai khuôn mặt, hai tài khoản cùng host và một subdomain không được lưu. Kiểm tra hủy quét, đổi/xóa credential trong lúc quét và camera lỗi đều không điền. Kiểm tra Passkeys vẫn đăng nhập được. Ghi rõ API hoạt động theo định danh do macOS cung cấp, nên cần kiểm chứng hình dạng định danh thực tế trên Safari trước khi bật rộng rãi.

## Cách dùng bản pilot

1. Build và ký với team có quyền **AutoFill Credential Provider** theo [hướng dẫn ký bản pilot](passkeys-implementation-vi.md#build-bản-pilot-macos). Mở Gaze, đăng ký các khuôn mặt cần dùng với camera tích hợp.
2. Vào **Settings → Security → Website Passwords → Add Website…**. Nhập địa chỉ trang đăng nhập, tên tài khoản và mật khẩu. Chọn khuôn mặt rồi bấm **Save** và xác minh quyền sở hữu Mac.
3. Chọn **Open AutoFill Settings** và bật Gaze. Mở website bằng Safari, bấm vào trường tên đăng nhập hoặc mật khẩu và chọn Gaze từ danh sách AutoFill. Xác nhận website và tài khoản hiển thị, bấm **Scan Face**, làm theo hướng dẫn rồi kiểm tra biểu mẫu đã được điền đúng trước khi gửi.
4. Để đổi mật khẩu, chọn **Edit…**. Để chuyển quyền sang khuôn mặt khác trong cùng tài khoản, đổi **Face** và để trống ô mật khẩu. Nếu website chuyển trang đăng nhập sang tên miền phụ khác, thêm mục cho host mới với mật khẩu đã xác nhận.

| Mục đã lưu | Yêu cầu từ AutoFill | Kết quả cần thấy |
| --- | --- | --- |
| `login.example.com`, tài khoản An, khuôn mặt An | URL HTTPS đúng host | Chọn sẵn An. Chỉ điền sau khi xác minh An. |
| Thêm Bình trên cùng host | URL HTTPS đúng host | Chọn An hoặc Bình. Camera chỉ xác minh khuôn mặt được gán cho tài khoản đã chọn. |
| `login.example.com` | `auth.example.com`, URL HTTP hoặc chuỗi domain thiếu URL HTTPS | Không trả mật khẩu. |
| Một mục có khuôn mặt bị tắt hoặc xóa | Đúng URL HTTPS | Mục hiện **Face needs reassignment** trong Settings và không được đưa vào AutoFill. |
| Một mục đang sửa hoặc bị xóa khi quét | Đúng URL HTTPS | Yêu cầu cũ không thể đọc giá trị đã đổi. |
