import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Xtream Codes panels are loose with types: ids arrive as numbers or strings, booleans as "0"/"1",
/// missing values as null or "". This reads all of that.
public enum XtreamParser {
    public static func parseAccount(_ body: Data) throws -> AccountInfo {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw AppError("The server did not return a valid Xtream Codes response. Check the server URL.")
        }
        guard let user = root["user_info"] as? [String: Any], int(user["auth"]) == 1 else {
            throw AppError("Invalid username or password.")
        }
        let status = str(user["status"]) ?? "Unknown"
        guard status.lowercased() == "active" else { throw AppError("Account status: \(status)") }
        return AccountInfo(
            status: status,
            expiresAt: long(user["exp_date"]),
            maxConnections: int(user["max_connections"]),
            activeConnections: int(user["active_cons"]),
            isTrial: int(user["is_trial"]) == 1
        )
    }

    public static func parseCategories(_ body: Data) -> [Category] {
        rows(body).compactMap { o in
            guard let id = str(o["category_id"]) else { return nil }
            return Category(id: id, name: name(o["category_name"]) ?? "Category \(id)")
        }
    }

    public static func parseLiveStreams(_ body: Data) -> [Channel] {
        rows(body).compactMap { o in
            guard let id = int(o["stream_id"]) else { return nil }
            let icon = str(o["stream_icon"])
            return Channel(
                id,
                name(o["name"]) ?? "Channel \(id)",
                icon: icon?.hasPrefix("http") == true ? icon : nil,
                categoryId: str(o["category_id"]),
                epgChannelId: str(o["epg_channel_id"]),
                num: int(o["num"]) ?? 0
            )
        }
    }

    /// Titles and descriptions are base64.
    public static func parseShortEpg(_ body: Data) -> [EpgEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let listings = root["epg_listings"] as? [Any] else { return [] }
        func text(_ value: Any?) -> String {
            guard let raw = str(value) else { return "" }
            return Data(base64Encoded: raw, options: .ignoreUnknownCharacters).flatMap { String(data: $0, encoding: .utf8) } ?? raw
        }
        return listings.compactMap { item in
            guard let o = item as? [String: Any], let start = long(o["start_timestamp"]),
                  let end = long(o["stop_timestamp"]) ?? long(o["end_timestamp"]) else { return nil }
            return EpgEntry(title: text(o["title"]), description: text(o["description"]), start: start, end: end)
        }
    }

    private static func rows(_ body: Data) -> [[String: Any]] {
        ((try? JSONSerialization.jsonObject(with: body)) as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    private static func name(_ value: Any?) -> String? {
        let text = str(value)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private static func str(_ value: Any?) -> String? {
        let text: String
        switch value {
        case let s as String: text = s
        case let n as NSNumber: text = n.stringValue
        case let i as Int: text = String(i)
        case let d as Double: text = d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
        default: return nil
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text == "null" ? nil : text
    }

    private static func long(_ value: Any?) -> Int64? {
        if let b = value as? Bool, !(value is String), (value as? NSNumber).map({ $0 != 0 && $0 != 1 }) != true { return b ? 1 : 0 }
        guard let s = str(value)?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let i = Int64(s) { return i }
        guard let d = Double(s), d.isFinite, abs(d) < 9e18 else { return nil }
        return Int64(d)
    }

    private static func int(_ value: Any?) -> Int? { long(value).flatMap { Int(exactly: $0) } }
}

/// Sends requests; replaced in tests.
public protocol HTTPSending: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public let userAgent = "BunnyPlayer/0.1 (iOS)"

public final class HTTPClient: HTTPSending {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        session = URLSession(configuration: config)
    }

    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

public struct XtreamClient: Sendable {
    private let http: HTTPSending

    public init(_ http: HTTPSending) { self.http = http }

    public func authenticate(_ creds: Credentials) async throws -> AccountInfo {
        try XtreamParser.parseAccount(try await get(ServerUrls.playerApi(creds)))
    }

    public func categories(_ creds: Credentials) async throws -> Data {
        try await get(ServerUrls.playerApi(creds, action: "get_live_categories"))
    }

    public func streams(_ creds: Credentials, categoryId: String? = nil) async throws -> Data {
        try await get(ServerUrls.playerApi(creds, action: "get_live_streams", extra: categoryId.map { [("category_id", $0)] } ?? []))
    }

    public func shortEpg(_ creds: Credentials, _ streamId: Int, limit: Int = 12) async throws -> [EpgEntry] {
        let url = ServerUrls.playerApi(creds, action: "get_short_epg", extra: [("stream_id", "\(streamId)"), ("limit", "\(limit)")])
        return XtreamParser.parseShortEpg(try await get(url))
    }

    private func get(_ url: URL?) async throws -> Data {
        guard let url else { throw AppError("The server address isn't valid.") }
        let (data, status) = try await http.send(URLRequest(url: url))
        switch status {
        case 200..<300: return data
        case 401, 403: throw AppError("Access denied by the server (HTTP \(status)). Check your username and password.")
        case 404: throw AppError("Server URL not found (HTTP 404). Check the server address.")
        default: throw AppError("Server error: HTTP \(status)")
        }
    }
}
