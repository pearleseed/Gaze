import Foundation
import Testing
@testable import GazeApp

struct BrowserPasswordConnectionTests {
	@Test func hostReceivesOnlyAnExactHTTPSOrigin() throws {
		func request(_ origin: String) throws -> BrowserPasswordRequest {
			let bytes = try JSONEncoder().encode(["command": "list", "origin": origin])
			return try #require(BrowserPasswordMessage.decode(bytes, length: bytes.count))
		}
		#expect(try request("https://login.example.com").exactHost == "login.example.com")
		for origin in ["https://login.example.com/path", "https://login.example.com:443", "http://login.example.com",
			"https://LOGIN.example.com", "https://account@login.example.com", "https://example.com:8443"] {
			#expect(try request(origin).exactHost == nil)
		}
	}

	@Test func nativeFramesRequireValidSizeAndCompleteJSON() throws {
		let command = ["command": "list", "origin": "https://login.example.com"]
		let framed = try BrowserPasswordMessage.frame(command)
		let header = Data(framed.prefix(4))
		let bytes = Data(framed.dropFirst(4))
		#expect(BrowserPasswordMessage.length(header) == bytes.count)
		#expect(BrowserPasswordMessage.decode(bytes, length: bytes.count)?.command == .list)
		#expect(BrowserPasswordMessage.decode(bytes, length: bytes.count + 1) == nil)
		#expect(BrowserPasswordMessage.length(Data(repeating: 0, count: 4)) == nil)
		#expect(BrowserPasswordMessage.length(Data(repeating: 0xff, count: 4)) == nil)
		#expect(BrowserPasswordMessage.length(Data()) == nil)
	}
}
