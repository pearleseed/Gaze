<div align="center">
  <img src="docs/images/icon.png" width="128" alt="Gaze app icon" />
  <h1>Gaze</h1>
  <p>On-device face recognition for unlocking your Mac and protecting selected apps.</p>
  <p>
    <img src="docs/images/badge-macos.png" width="179" alt="macOS 26 or later" />
    <img src="docs/images/badge-swift.png" width="112" alt="Swift 6" />
    <a href="LICENSE"><img src="docs/images/badge-license.png" width="143" alt="MIT license" /></a>
  </p>
  <p><a href="https://github.com/pearleseed/Gaze/releases/latest">Download the latest release</a></p>
</div>

<p align="center">
  <img src="docs/images/hero.png" width="100%" alt="Gaze showing face recognition in its notch panel on the macOS lock screen" />
</p>

## Install and set up

1. Download the `arm64` DMG for Apple Silicon or the `x86_64` DMG for Intel from the [latest release](https://github.com/pearleseed/Gaze/releases/latest). Gaze requires macOS 26 or later, a Secure Enclave for enrolled data, and a compatible camera. Use the built-in camera for Password Fill.
2. Drag Gaze into `/Applications` and open it. The GitHub builds are signed ad-hoc and distributed without Apple notarization. If macOS blocks the first launch, verify the DMG against its SHA-256 file, then use **System Settings → Privacy & Security → Open Anyway** for Gaze.
3. Follow the setup guide to grant Camera access and enroll your face. Try **Recognition only** to see the match without storing your Mac password. Choose **Unlock my Mac** and grant Accessibility if you want Gaze to enter your Mac login password after verification.
4. Open Gaze from the menu bar to manage enrolled faces, learn the movement prompts, or adjust the lock-screen panel. App updates live in **Settings → General → Updates**.

## Features

| Area | What Gaze does |
| --- | --- |
| **Mac unlock** | Recognizes an enrolled face while the screen is locked. The notch or Dynamic Island-style panel shows recognition and movement cues. **Unlock my Mac** uses your stored Mac login password after verification. You can still use your password or Touch ID where macOS allows it. |
| **Liveness and attempt history** | Checks face matches, camera evidence, and liveness before approving a request. View unlock attempts and adjust movement challenges in Settings. |
| **Walk-away lock** | Optionally locks your Mac when the camera no longer detects your presence. |
| **App Lock** | Covers selected apps with a verification screen and supports configurable relocking. The Finder extension exposes App Lock actions. |
| **Admin approvals** | Optional face approval for supported administrator prompts and a separately enabled PAM integration for `sudo`. |
| **Appearance and Notch** | Choose Follow System, Light, Dark, or Semi Liquid Glass for Gaze’s windows. Notch settings control the lock-screen panel’s shape, material, captions, and presentation. |
| **Updates** | Sparkle checks architecture-specific release feeds and verifies update signatures before extraction. |

### Password Fill preview

- **Chrome and Edge** use the bundled Chromium extension with a per-browser Native Messaging connection. Set up accounts under **Settings → Security → Website Passwords**, then use **Browser Connection** to connect the browser and reveal the extension. Gaze verifies the assigned face before filling an eligible HTTPS login form. Submit the form yourself.
- **1Password and Bitwarden desktop** use a separate opt-in shortcut to fill a selected secure field. Availability depends on whether the installed app exposes a writable field through Accessibility.
- **Safari and system AutoFill** are a separate Credential Provider pilot. A pilot build needs Apple provisioning and entitlements for both Gaze and the extension. The regular GitHub DMGs ship the Chromium extension and omit the Credential Provider.

See the [Password Fill guide and compatibility status](docs/password-fill-implementation-vi.md) and the [Passkeys pilot build guide](docs/passkeys-implementation-vi.md).

## Privacy and security

Gaze processes camera frames and matches faces on your Mac. It stores encrypted face templates locally. When you enable password-based unlock or save a password for filling, Gaze stores the credential in an encrypted local vault backed by the Secure Enclave. Gaze reads the Mac credential to enter it after successful verification.

Gaze uses a standard camera. Liveness and anti-spoofing reduce risk from replay attempts, and biometric matches can still be wrong. App Lock controls access to a window and the selected apps’ data remains subject to each app’s own protections. Report issues through [GitHub Issues](https://github.com/pearleseed/Gaze/issues).

## Source layout

Gaze is a Swift 6 package linked into the macOS targets in `Gaze.xcodeproj`.

| Path | Responsibility |
| --- | --- |
| `Sources/GazeEntry`, `Sources/GazeApp` | App entry point, lifecycle, menu bar, onboarding, Settings, and handoff to native integrations |
| `Sources/GazeCore` | Preferences, shared identity, Keychain, Secure Enclave vault, and App Lock state |
| `Sources/GazeDesign`, `Sources/GazeTourKit` | Appearance, SwiftUI controls, Metal companion rendering, and guided tours |
| `Sources/GazeCamera`, `Sources/GazeRecognition` | Camera capture and frame handling, Core ML embeddings, anti-spoofing, and movement challenges |
| `Sources/GazeLockScreen` | SkyLight space placement, notch and unlock UI, App Lock shield, and development previews |
| `Sources/GazeSecurity` | Lock and presence lifecycle, authentication policy, guarded password entry, and administrator approval flows |
| `Sources/GazePasskeys`, `Sources/PasskeyExtension`, `BrowserExtension` | Credential storage and verification, the optional macOS Credential Provider, and Chromium form fill |
| `Sources/FinderExtension`, `Sources/PAM` | Finder actions and the native `sudo` authentication module |
| `Sources/GazeUpdates` | Sparkle integration and architecture-specific update feeds |
| `Resources`, `Tools`, `Tests` | Bundled assets and configuration, development and release tooling, and regression tests |

## Build and test

Use macOS 26 or later with Xcode 26 or newer. Open `Gaze.xcodeproj` and select the **Gaze** scheme, or run the local bundle build from the repository root.

```sh
./build.sh
open build/Gaze.app
```

Source checkouts may require separately provisioned model files and local signing settings. See [build and release tooling](Tools/README.md) and [third-party notices](NOTICE.md).

```sh
./Tests/run.sh          # Swift and product/release boundary checks
./Tests/run.sh --all    # Also runs desktop integration harnesses
```

See the [testing guide](Tests/README.md) for narrower commands and local integration prerequisites.

## License and acknowledgments

Gaze is released under the [MIT License](LICENSE). The project builds on work from InsightFace, Sapphire, MediaPipe Iris, TourKit, Atoll, SkyLightWindow, Glance, and the Face Spoof Detection dataset. Attribution, model sourcing, and applicable third-party terms are recorded in [NOTICE.md](NOTICE.md).
