import Foundation
import SQLite3

/// Local sign-in evidence only. X can revoke a session before its cookie expires.
enum ChromeXSession {
    static func isPost(_ link: String) -> Bool {
        guard let url = URLComponents(string: link), let host = url.host?.lowercased(),
            url.user == nil, url.password == nil, url.port == nil,
            ["https", "http"].contains(url.scheme?.lowercased()),
            ["x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"].contains(host)
        else { return false }
        let path = #"^/(?:[a-zA-Z0-9_]+|i/web)/status/[0-9]+(?:/(?:photo|video)/[0-9]+)?/?$"#
        return url.percentEncodedPath.range(of: path, options: .regularExpression) != nil
    }

    /// Scan off the main actor, once per download. A busy or unreadable database
    /// must not make another account appear to be the only signed-in one.
    static func profiles(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date()
    ) async -> [BrowserCookieProfile] {
        guard let directory = CookieBrowser.chrome.chromiumProfileRoot else { return [] }
        let root = homeDirectory.appendingPathComponent(directory).resolvingSymlinksInPath()
        let profiles = BrowserCookieProfileDiscovery.profiles(for: .chrome, homeDirectory: homeDirectory)
        var matches: [BrowserCookieProfile] = []
        for profile in profiles {
            // Chrome also supports custom directory names. Only accept single
            // path components that the tools can take as literal profile IDs.
            let id = profile.id
            guard !Task.isCancelled, !id.isEmpty, id != ".", id != "..",
                id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                id.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\\").union(.controlCharacters)) == nil
            else { return [] }
            let folder = root.appendingPathComponent(id)
            for path in ["Network/Cookies", "Cookies"] {
                let file = folder.appendingPathComponent(path)
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular,
                        file.resolvingSymlinksInPath().path == file.path,
                        let signedIn = hasLogin(in: file, now: now)
                    else { return [] }
                    if signedIn { matches.append(profile) }
                    break
                } catch CocoaError.fileReadNoSuchFile {
                    continue
                } catch {
                    return []
                }
            }
        }
        return matches
    }

    /// Query only the existence of an unpartitioned X login. No values,
    /// decryption, browser launch, or network requests are needed.
    private static func hasLogin(in file: URL, now: Date) -> Bool? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        let sql = """
            SELECT 1 FROM cookies
            WHERE host_key IN ('.x.com', 'x.com') AND name = 'auth_token'
              AND path = '/' AND top_frame_site_key = ''
              AND (expires_utc = 0 OR expires_utc > ?)
            LIMIT 1
            """
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        // Chrome stores microseconds since 1601-01-01 UTC.
        let timestamp = Int64((now.timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK,
            sqlite3_bind_int64(query, 1, timestamp) == SQLITE_OK
        else { return nil }
        switch sqlite3_step(query) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: return nil
        }
    }
}
