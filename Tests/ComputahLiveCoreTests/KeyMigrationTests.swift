import XCTest
@testable import ComputahLiveCore

final class KeyMigrationTests: XCTestCase {
    func testPrivateKeyVaultPersistsWithStrictPermissionsAndDeletesCleanly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ProviderKeyVault(directory: dir)
        try store.save("new", for: .openAIResponses)
        try store.save("other", for: .gemini)

        let dirPerms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int)
        XCTAssertEqual(dirPerms & 0o777, 0o700)

        let openAIFile = APIKeyStore.fileURL(for: .openAIResponses, directory: dir)
        let filePerms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: openAIFile.path)[.posixPermissions] as? Int)
        XCTAssertEqual(filePerms & 0o777, 0o600)

        XCTAssertEqual(try store.load(.openAIResponses), "new")
        XCTAssertEqual(try store.load(.gemini), "other")
        XCTAssertNil(try store.load(.offlineRehearsal))

        try store.save(nil, for: .openAIResponses)
        XCTAssertNil(try store.load(.openAIResponses))
        XCTAssertFalse(FileManager.default.fileExists(atPath: openAIFile.path))
        XCTAssertEqual(try store.load(.gemini), "other")
    }
}
