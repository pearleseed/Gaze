import AVFoundation
import AppKit
import GazeCore

extension SettingsView {
	static var cameraAuthorized: Bool {
		if ProductCaptureDemo.isOn { return true }
		return AVCaptureDevice.authorizationStatus(for: .video) == .authorized
	}
}

@MainActor
extension GazeBrand {
	private static let cachedCaptureDemoAppIcon: NSImage? = {
		guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") else { return nil }
		return NSImage(contentsOf: url)
	}()

	private static let cachedWorkspaceAppIcon: NSImage = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

	/// The capture tool's fresh ad-hoc bundle gets a generic icon from Launch Services
	/// until it is indexed, so under capture it reads the Gaze icon file directly.
	static var appIcon: NSImage {
		if ProductCaptureDemo.isOn, let icon = cachedCaptureDemoAppIcon {
			return icon
		}
		return cachedWorkspaceAppIcon
	}
}
