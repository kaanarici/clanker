import XCTest
@testable import ComputahLiveCore

final class KeyMigrationTests: XCTestCase {
    func testMigrationRequiresVerifiedStorageAndKeepsTheOnlyCopyOnFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("openai-api-key")
        try Data("fixture\n".utf8).write(to: file)
        var items = [String: String]()
        var locked = true
        var corrupt = true
        let store = ProviderKeyVault(directory: dir, read: {
            if locked { throw CocoaError(.fileReadNoPermission) }
            return items[$0]
        }, write: { id, value in items[id] = corrupt ? nil : value })
        XCTAssertThrowsError(try store.load(.openAIResponses))
        XCTAssertTrue(items.isEmpty)
        locked = false
        XCTAssertThrowsError(try store.load(.openAIResponses))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "fixture\n")
        corrupt = false
        XCTAssertEqual(try store.load(.openAIResponses), "fixture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try store.save("new", for: .openAIResponses)
        try store.save("other", for: .gemini)
        XCTAssertEqual(try store.load(.openAIResponses), "new")
        XCTAssertEqual(try store.load(.gemini), "other")
        XCTAssertNil(try store.load(.offlineRehearsal))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        try store.save(nil, for: .openAIResponses)
        XCTAssertNil(try store.load(.openAIResponses))
        XCTAssertEqual(try store.load(.gemini), "other")
    }
}
