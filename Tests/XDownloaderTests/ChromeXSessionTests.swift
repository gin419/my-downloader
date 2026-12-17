import SQLite3
import XCTest

@testable import XDownloader

final class ChromeXSessionTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { home.appendingPathComponent("Library/Application Support/Google/Chrome") }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: home.path) { try FileManager.default.removeItem(at: home) }
    }

    private func makeProfiles(_ ids: [String]) throws {
        var cache: [String: [String: String]] = [:]
        for id in ids {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(id), withIntermediateDirectories: true)
            cache[id] = ["name": "Name for \(id)"]
        }
        try JSONSerialization.data(withJSONObject: ["profile": ["info_cache": cache]])
            .write(to: root.appendingPathComponent("Local State"))
    }

    // No value or encrypted_value column. Detection only needs cookie metadata.
    private func database(_ relativePath: String, rows: String) throws {
        let file = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        let sql = """
            CREATE TABLE cookies(host_key TEXT, name TEXT, path TEXT, top_frame_site_key TEXT, expires_utc INTEGER);
            INSERT INTO cookies VALUES \(rows);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    func testFindsOnlyUnexpiredUnpartitionedXLoginWithoutReadingValues() async throws {
        try makeProfiles(["Default", "Profile 2", "Profile 3"])
        try database(
            "Default/Cookies",
            rows: """
                ('.x.com','auth_token','/','',11644473600000000),
                ('.x.com','auth_token','/','https://elsewhere.example',0),
                ('.x.com','auth_token','/other','',0),
                ('.notx.com','auth_token','/','',0),
                ('.x.com','ct0','/','',0)
                """)
        try database("Profile 2/Network/Cookies", rows: "('.x.com','auth_token','/','',11644473601000000)")
        let profiles = await ChromeXSession.profiles(homeDirectory: home, now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(profiles, [BrowserCookieProfile(id: "Profile 2", displayName: "Name for Profile 2")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Profile 3/Cookies").path))
    }

    func testMultipleProfilesAndLogoutAreDetectedOnEachScan() async throws {
        try makeProfiles(["Default", "Profile 2"])
        for id in ["Default", "Profile 2"] {
            try database("\(id)/Cookies", rows: "('.x.com','auth_token','/','',0)")
        }
        let both = await ChromeXSession.profiles(homeDirectory: home)
        XCTAssertEqual(both.map(\.id), ["Default", "Profile 2"])
        try FileManager.default.removeItem(at: root.appendingPathComponent("Profile 2/Cookies"))
        let after = await ChromeXSession.profiles(homeDirectory: home)
        XCTAssertEqual(after.map(\.id), ["Default"])
    }

    func testCustomDirectoryCountsWhenDecidingIfASignInIsUnique() async throws {
        try makeProfiles(["Default", "My Work"])
        for id in ["Default", "My Work"] {
            try database("\(id)/Cookies", rows: "('.x.com','auth_token','/','',0)")
        }
        let profiles = await ChromeXSession.profiles(homeDirectory: home)
        XCTAssertEqual(profiles.map(\.id), ["Default", "My Work"])
    }

    func testUnreadableDatabaseDoesNotMakeAnotherAccountLookUnique() async throws {
        try makeProfiles(["Default", "Profile 2"])
        try Data("invalid database".utf8).write(to: root.appendingPathComponent("Default/Cookies"))
        try database("Profile 2/Cookies", rows: "('.x.com','auth_token','/','',0)")
        let profiles = await ChromeXSession.profiles(homeDirectory: home)
        XCTAssertTrue(profiles.isEmpty)
    }

    func testOnlyRealXPostLinksCanUseAnotherProfile() {
        for link in [
            "https://x.com/a/status/123/photo/1", "https://x.com/a/status/123?a=test", "https://mobile.twitter.com/a/status/123",
            "https://x.com/i/web/status/123",
        ] {
            XCTAssertTrue(ChromeXSession.isPost(link), link)
        }
        for link in [
            "https://notx.com/a/status/123", "https://x.com.example/a/status/123", "https://example.org/?next=https://x.com/a/status/123",
            "https://x.com/a/status/123abc", "https://x.com/not/a/post/status/123", "https://x.com/a/status/123/other",
            "https://x.com/user/likes", "https://x.com/?next=/status/123",
        ] {
            XCTAssertFalse(ChromeXSession.isPost(link), link)
        }
    }
}
