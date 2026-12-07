import Foundation
import GazeCamera
import GazeRecognition
import Testing

@testable import GazeApp

private struct ReadoutStubEmbedder: FaceEmbedder {
	let identifier = "readout-stub"
	let usesCosineSimilarity = true
	let matchThreshold: Float = 0.6

	func embed(_ sample: FaceSample) -> Faceprint? { nil }
	func similarity(_ a: Faceprint, _ b: Faceprint) -> Float { 0 }
}

@Suite("RecognitionTestState Readout Diagnostics Gating")
@MainActor
struct RecognitionTestStateTests {
	@Test func readoutSkipsDiagnosticRowsWhenDiagnosticsExcluded() {
		let store = FaceEnrollmentStore(
			baseEmbedder: ReadoutStubEmbedder(),
			loadVault: { _ in nil },
			storeVault: { _, _ in },
			removeVault: { _ in },
			authorizeAdd: { true }
		)
		let state = RecognitionTestState()

		let compact = state.readout(store: store, includeDiagnostics: false)
		#expect(compact.diagnosticRows.isEmpty)
		#expect(compact.status == "Not enrolled")
		#expect(compact.instruction == "Enroll your face to try this.")

		let detailed = state.readout(store: store, includeDiagnostics: true)
		#expect(!detailed.diagnosticRows.isEmpty)
		#expect(detailed.diagnosticRows.contains { $0.0 == "At the lock screen" })

		let defaultReadout = state.readout(store: store)
		#expect(defaultReadout.diagnosticRows.count == detailed.diagnosticRows.count)
	}
}
