import XCTest
@testable import ClankerCore

final class UpdaterTests: XCTestCase {
    func testVersionsCompareNumericallyPartByPart() throws {
        let v = { (s: String) in try XCTUnwrap(AppVersion(s)) }
        XCTAssertLessThan(try v("0.1.0"), try v("0.2.0"))
        XCTAssertLessThan(try v("0.9.0"), try v("0.10.0"))
        XCTAssertEqual(try v("v1.2"), try v("1.2.0"))
        XCTAssertFalse(try v("1.0.0") < v("1.0"))
        XCTAssertNil(AppVersion("beta"))
        XCTAssertNil(AppVersion("1.x"))
    }

    func testTheReleaseIsTheAppZipWithItsChecksum() throws {
        let json = """
        {"tag_name":"v0.2.0","html_url":"https://github.com/kaanarici/clanker/releases/tag/v0.2.0","assets":[
          {"name":"Clanker-0.2.0-macOS-arm64.zip.sha256","browser_download_url":"https://example.com/a.zip.sha256"},
          {"name":"notes.txt","browser_download_url":"https://example.com/notes.txt"},
          {"name":"Clanker-0.2.0-macOS-arm64.zip","browser_download_url":"https://example.com/a.zip"}]}
        """
        let release = try XCTUnwrap(Updater.release(fromGitHubJSON: Data(json.utf8)))
        XCTAssertEqual(release.version, AppVersion("0.2.0"))
        XCTAssertEqual(release.zipURL.absoluteString, "https://example.com/a.zip")
        XCTAssertEqual(release.checksumURL.absoluteString, "https://example.com/a.zip.sha256")
    }

    func testAReleaseWithoutAChecksumIsNotOffered() throws {
        let json = """
        {"tag_name":"v0.2.0","assets":[{"name":"Clanker-0.2.0-macOS-arm64.zip","browser_download_url":"https://example.com/a.zip"}]}
        """
        XCTAssertNil(try Updater.release(fromGitHubJSON: Data(json.utf8)))
    }

    func testAMismatchedChecksumRefusesTheDownload() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString).zip")
        try Data("app".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        // shasum -a 256 of "app"
        let right = "a172cedcae47474b615c54d510a5d84a8dea3032e958587430b413538be3f333  Clanker.zip"
        XCTAssertNoThrow(try Updater.verify(file, checksumFile: right))
        XCTAssertThrowsError(try Updater.verify(file, checksumFile: String(repeating: "0", count: 64))) {
            XCTAssertEqual($0 as? Updater.Failure, .checksumMismatch)
        }
        XCTAssertThrowsError(try Updater.verify(file, checksumFile: ""))
    }

    func testTheSwapRefusesAnotherAppAndKeepsTheInstalledCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("updater-swap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), id: "io.example.mine")
        let other = try makeApp(in: root.appendingPathComponent("payload"), id: "io.example.other")
        let zip = root.appendingPathComponent("update.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", other.path, zip.path])
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Updater.unpackAndSwap(zip: zip, in: work, replacing: installed, bundleID: "io.example.mine")) {
            XCTAssertEqual($0 as? Updater.Failure, .notTheSameApp)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
    }

    func testAnUnsignedCopyOrAWrongChecksumNeverReplacesTheApp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("updater-refuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), id: "io.example.mine")
        let unsigned = try makeApp(in: root.appendingPathComponent("payload"), id: "io.example.mine")
        let zip = root.appendingPathComponent("update.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", unsigned.path, zip.path])
        let work = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Updater.unpackAndSwap(zip: zip, in: work, replacing: installed, bundleID: "io.example.mine")) {
            XCTAssertEqual($0 as? Updater.Failure, .invalidSignature)
        }

        // The whole install, with every download answered by the zip: its own bytes are not its checksum.
        let http = MockHTTP(status: 200, body: try Data(contentsOf: zip))
        let url = URL(string: "https://example.com/a.zip")!
        let release = Updater.Release(version: try XCTUnwrap(AppVersion("9.9.9")), zipURL: url, checksumURL: url, pageURL: url)
        do {
            _ = try await Updater.install(release, replacing: installed, bundleID: "io.example.mine", session: http.session)
            XCTFail("installed an unchecked download")
        } catch { XCTAssertEqual(error as? Updater.Failure, .checksumMismatch) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
    }

    func testUpdatesAreLookedForDailyAndLaterIsNotNever() {
        let now = Date(), day = 86_400.0
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: nil, now: now))
        XCTAssertFalse(UpdateSchedule.isDue(lastCheck: now - day / 2, now: now))
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: now - day, now: now))
        XCTAssertFalse(UpdateSchedule.mayOffer("1.2.0", declined: "1.2.0", at: now - day, now: now))
        XCTAssertTrue(UpdateSchedule.mayOffer("1.2.0", declined: "1.2.0", at: now - 8 * day, now: now))
        XCTAssertTrue(UpdateSchedule.mayOffer("1.2.1", declined: "1.2.0", at: now, now: now))
    }

    func testReleaseRejectsInsecureHTTPDownloadURLsAndInstallRejectsHTTP500() async throws {
        let insecure = """
        {"tag_name":"v0.2.0","html_url":"http://example.com/release","assets":[
          {"name":"Clanker-0.2.0-macOS-arm64.zip.sha256","browser_download_url":"https://example.com/a.zip.sha256"},
          {"name":"Clanker-0.2.0-macOS-arm64.zip","browser_download_url":"http://example.com/a.zip"}]}
        """
        XCTAssertNil(try Updater.release(fromGitHubJSON: Data(insecure.utf8)))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("updater-500-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), id: "io.example.mine")
        let http = MockHTTP(status: 500, body: Data("Internal Server Error".utf8))
        let url = URL(string: "https://example.com/a.zip")!
        let release = Updater.Release(version: try XCTUnwrap(AppVersion("9.9.9")), zipURL: url, checksumURL: url, pageURL: url)
        do {
            _ = try await Updater.install(release, replacing: installed, bundleID: "io.example.mine", session: http.session)
            XCTFail("expected HTTP 500 to fail")
        } catch Updater.Failure.cannotReplace(let detail) {
            XCTAssertTrue(detail.contains("500"), detail)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
    }

    private func makeApp(in folder: URL, id: String) throws -> URL {
        let app = folder.appendingPathComponent("Clanker.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": "0.1.0", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }
}
