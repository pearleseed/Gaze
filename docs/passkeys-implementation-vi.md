# Kế hoạch triển khai đăng nhập bằng passkey với Gaze

**Mục tiêu** · Tạo và dùng passkey do Gaze quản lý trên cùng một Mac. Người dùng chọn Gaze trong hộp thoại của macOS, bấm quét và xác minh bằng khuôn mặt trong chính hộp thoại đó.

**Kiến trúc** · `GazePasskeyProvider.appex` nhận yêu cầu qua AuthenticationServices. Module `GazePasskeys` dùng lại GazeCamera và GazeRecognition, giữ hồ sơ xác minh đã chọn trong Keychain và ký bằng khóa Secure Enclave theo từng credential. App Gaze cung cấp mục thiết lập và quản lý credential. Thiết kế tham chiếu nằm trong [báo cáo khả thi](passkeys-face-feasibility-vi.md).

**Phạm vi pilot** · macOS 26+, Mac có Secure Enclave và camera tích hợp. Khóa gắn với thiết bị, ES256, credential discoverable, attestation `none`. Thử trước với Safari và một RP thử nghiệm. Bản pilot dùng định danh ký có quyền AutoFill và Keychain Sharing. Người dùng thử nghiệm cần giữ một phương thức khôi phục ở RP vì passkey Gaze ở trên một Mac.

## Công việc và tiêu chí kiểm tra

- [x] **Định dạng WebAuthn.** Thêm `PasskeyWebAuthn.swift` và `PasskeyWebAuthnTests.swift`. Kiểm thử cờ `UP`/`UV` cho assertion, cờ `AT` chỉ ở registration, RP ID hash, chiều dài credential ID, tọa độ COSE ES256, CBOR attestation `none` và chữ ký DER cho `authenticatorData || clientDataHash`. Từ chối RP ID, public key hoặc hash sai định dạng. Giữ bộ đếm ở 0 theo WebAuthn.
- [x] **Kho credential và thiết lập.** Thêm `PasskeyStore.swift` và `SettingsPasskeysSection.swift`. Dùng một nhóm Keychain riêng cho app và extension. Người dùng xác minh quyền sở hữu Mac để chọn một khuôn mặt hiện có cho Passkeys. Lưu bản sao mẫu gốc của đúng khuôn mặt, không có ảnh, ghim camera tích hợp và mã phiên bản enrollment. Dùng khóa ký Secure Enclave riêng cho từng credential, mã hóa blob khóa bằng Keychain, không dự phòng bằng khóa phần mềm. Cho xem và xóa credential trong Gaze. Việc tắt hồ sơ dừng xác minh cho các passkey thuộc hồ sơ đó.
- [x] **Xác minh trong hộp thoại.** Thêm `PasskeyFaceVerifier.swift`. Chỉ bật camera sau thao tác chủ động. Bắt buộc so khớp toàn mặt, anti-spoof, khung hình mới liên tục và một thử thách chuyển động ngẫu nhiên. Dừng khi đóng UI, người dùng hủy, camera lỗi, khóa/đổi phiên hoặc quá thời gian. Ràng buộc kết quả với hồ sơ và đúng yêu cầu đang hiển thị, đối chiếu lại ngay trước thao tác ký.
- [x] **Tích hợp AuthenticationServices.** Thêm target `GazePasskeyProvider` trong `Gaze.xcodeproj`. Hỗ trợ đăng ký có giao diện, chọn credential theo đúng RP/allow-list và đăng nhập có giao diện. Nhánh nền yêu cầu tương tác. Kiểm tra `excludeCredentials`. Khai báo `ProvidesPasskeys`, camera, sandbox của extension, đồng bộ danh sách gợi ý qua `ASCredentialIdentityStore`. Đóng gói resource cần thiết từ luồng staging Core ML hiện có. Không giả lập thêm các WebAuthn extension tùy chọn.
- [x] **Đóng gói.** Chạy kiểm thử Passkeys và build pilot arm64. Kiểm tra `.appex`, tên entry Objective-C, Info.plist và model bên trong bundle.
- [ ] **Xác minh trên thiết bị.** Trên bản ký có profile hợp lệ, bật Gaze trong AutoFill và kiểm tra Safari tạo credential, ký lại sau khi khởi động lại trình duyệt, hủy, từ chối camera và xóa credential. Kiểm tra origin, RP, chữ ký, `UP` và `UV` trên RP thử nghiệm. Thử nghiệm có camera và đo chống giả mạo là điều kiện để chuyển sang phát hành rộng rãi.

## Nguồn kỹ thuật

[Apple Credential Provider](https://developer.apple.com/documentation/authenticationservices/ascredentialproviderviewcontroller) · [Apple Passkey request](https://developer.apple.com/documentation/authenticationservices/aspasskeycredentialrequest) · [W3C WebAuthn Level 3](https://www.w3.org/TR/webauthn-3/)

## Build bản pilot macOS

1. Trong Apple Developer, dùng một team có quyền **AutoFill Credential Provider** và cấu hình hai App ID `com.pearleseed.Gaze` và `com.pearleseed.Gaze.PasskeyProvider`. Cho phép nhóm Keychain `<AppIdentifierPrefix>.com.pearleseed.Gaze.Passkeys` trên cả hai profile. App và extension phải cùng prefix. Scheme Gaze cũng build Finder extension hiện có, nên Xcode cần profile của `com.pearleseed.Gaze.Finder` khi bắt buộc provisioning toàn scheme. Nếu đổi bundle ID cho bản nội bộ, cập nhật các identifier và quyền tương ứng trước khi tạo profile. [Apple về provisioning profile](https://developer.apple.com/help/account/reference/supported-capabilities-macos/) · [Apple về dùng chung Keychain](https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps)
2. Từ thư mục dự án, build vào thư mục riêng bằng Xcode. Đổi `YOUR_TEAM_ID` thành team đã cấu hình. Với profile quản lý thủ công, chọn profile từng target trong Signing & Capabilities và bỏ `CODE_SIGN_STYLE=Automatic` ở lệnh. Nếu team dùng quản lý tự động và Xcode cần tạo/cập nhật profile, chạy thêm `-allowProvisioningUpdates` sau khi đăng nhập đúng team.

   ```bash
   xcodebuild -project Gaze.xcodeproj -scheme Gaze -configuration Debug \
     -destination 'generic/platform=macOS' -derivedDataPath build/DerivedData/passkeys-signed \
     GAZE_ENABLE_PASSKEYS=YES DEVELOPMENT_TEAM=YOUR_TEAM_ID \
     CODE_SIGN_STYLE=Automatic PROVISIONING_PROFILE_REQUIRED=YES PROVISIONING_PROFILE_SUPPORTED=YES build
   ```

3. Kiểm tra chữ ký app và extension, sau đó mở bản pilot nằm trong `build/DerivedData/passkeys-signed/Build/Products/Debug/Gaze.app`. `GAZE_ENABLE_PASSKEYS=YES` kích hoạt entitlement và stage các model của extension. Bản portable từ `build.sh` tiếp tục dùng luồng đóng gói cũ. Chỉ bản pilot ký với profile tương ứng được dùng cho AutoFill.
4. Kiểm tra có `FaceEmbedding.mlmodelc` và `Spoof.mlmodelc` trong `GazePasskeyProvider.appex/Contents/Resources`. Dùng mô hình có quyền sử dụng phù hợp với mục đích pilot. Thiếu một trong hai mô hình sẽ dừng xác minh.

## Kiểm tra qua Safari

1. Trong Gaze, đăng ký khuôn mặt với camera tích hợp. Vào **Settings → Security → Passkeys**, chọn khuôn mặt và bấm **Set Up**. macOS kiểm tra quyền sở hữu Mac cho thao tác thiết lập một lần.
2. Bấm **Open AutoFill Settings**, bật trình cung cấp Gaze. Mở Safari, đăng nhập một tài khoản thử nghiệm trên RP có WebAuthn, vào phần bảo mật và tạo passkey. Chọn Gaze làm trình lưu, bấm **Scan Face** và làm chuyển động được yêu cầu. RP xác minh attestation, RP ID hash, `UP`, `UV` và ES256 trước khi lưu credential.
3. Đăng xuất. Chọn **Đăng nhập bằng passkey**, chọn credential Gaze, bấm **Scan Face** và làm thử thách. RP xác minh chữ ký challenge trước khi cấp phiên. Lặp lại sau khi đóng/mở Safari và khi RP có hai tài khoản. Nếu dịch vụ có cấu hình bắt buộc khóa USB hoặc attestation của hãng, xác nhận chính sách tương thích trước khi thử trên tài khoản thật.
4. Kiểm tra nhánh hủy giữa lúc quét, khóa Mac, từ chối camera, giữ ảnh đã in, credential khác RP và challenge cũ. Các trường hợp này phải kết thúc mà RP không nhận assertion hợp lệ. Xóa credential trong Gaze và ở phần bảo mật của dịch vụ. Tắt hoặc xóa khuôn mặt đã chọn trong Gaze sẽ thu hồi hồ sơ Passkeys. Credential thuộc hồ sơ đó vẫn hiện trong danh sách để người dùng biết cần xóa ở dịch vụ.
5. Kiểm tra bản mặc định vẫn có các luồng mở khóa Mac, App Lock và `sudo`. Từng luồng Passkeys cần thử với phiên bản Safari và macOS dự kiến hỗ trợ. Kiểm tra Chrome, Edge và Firefox riêng trước khi công bố tương thích.

## Kiểm thử tự động

- `swift test --filter GazePasskeysTests` kiểm định byte WebAuthn, chữ ký ES256, RP và tập credential. Test dùng khóa phần mềm trong bộ nhớ để kiểm tra định dạng. Bản app ký với Secure Enclave là bài kiểm tra thiết bị riêng.
- Build `GAZE_ENABLE_PASSKEYS=YES CODE_SIGNING_ALLOWED=NO` để kiểm tra biên dịch, bundle identifiers, extension point và model mà chưa cần profile. Build này không kiểm chứng được việc macOS cấp quyền Keychain, hiện Gaze trong hộp thoại hoặc mở camera.

## Kết quả xác minh trên máy phát triển

Bản pilot arm64 đã biên dịch với Xcode 27.2. Bundle chứa `GazePasskeyProvider.appex`, quyền khai báo camera trong Info.plist, entry Objective-C và hai mô hình Core ML cần thiết. Đã qua 180 kiểm thử Swift, gồm định dạng WebAuthn, chọn credential và thu hồi hồ sơ khi xóa khuôn mặt. Hai kiểm thử cài PAM bị treo trong lần chạy đầy đủ và được bỏ qua ở lần chạy hồi quy. Bộ kiểm thử đóng gói cũng đã qua. Secure Enclave của máy đã tạo, khôi phục và ký được bằng khóa P-256 thử nghiệm.

Lần thử tạo profile tự động được Apple từ chối vì team đang cấu hình không có tư cách thành viên phù hợp cho capability. Cần team được cấp quyền AutoFill Credential Provider và hai profile tương ứng để kiểm tra Gaze xuất hiện trong Safari, quét từ extension và đăng nhập thành công. Khả năng chống giả mạo của bản pilot cần đo trên máy thật trước khi bật cho tài khoản thực.
