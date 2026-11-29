import GazeApp

@main
enum GazeEntry {
	@MainActor
	static func main() {
		if BrowserPasswordNativeHost.startIfRequested() { return }
		GazeApp.main()
	}
}
