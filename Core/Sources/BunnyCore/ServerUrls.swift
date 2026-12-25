import Foundation

/// The Xtream Codes URL scheme.
public enum ServerUrls {
    /// Whatever was typed ("host:8080", "http://host:8080/", ".../player_api.php", an M3U link) as
    /// the bare address, e.g. "http://host:8080".
    public static func normalizeServer(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return s }
        if !s.contains("://") { s = "http://" + s }
        guard let c = URLComponents(string: s), let host = c.host, !host.isEmpty else { return trimSlashes(s) }
        let port = c.port.map { ":\($0)" } ?? ""
        // Keep any sub-path the panel lives under, minus the known endpoints.
        var path = c.percentEncodedPath
        if let known = path.range(of: "/(player_api\\.php|get\\.php|xmltv\\.php|panel_api\\.php).*$", options: .regularExpression) {
            path.removeSubrange(known)
        }
        return "\(c.scheme ?? "http")://\(host)\(port)\(trimSlashes(path))"
    }

    /// The login in a playlist link such as `http://host:8080/get.php?username=U&password=P&type=m3u_plus`.
    public static func parseM3uLink(_ link: String) -> Credentials? {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: text.contains("://") ? text : "http://" + text), let items = c.queryItems else { return nil }
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value?.replacingOccurrences(of: "+", with: " ")
        }
        guard let user = value("username"), let password = value("password") else { return nil }
        return Credentials(server: normalizeServer(text), username: user, password: password)
    }

    public static func playerApi(_ creds: Credentials, action: String? = nil, extra: [(String, String)] = []) -> URL? {
        var s = "\(creds.server)/player_api.php?username=\(enc(creds.username))&password=\(enc(creds.password))"
        if let action { s += "&action=\(action)" }
        for (k, v) in extra { s += "&\(k)=\(enc(v))" }
        return URL(string: s)
    }

    public static func liveStream(_ creds: Credentials, _ streamId: Int, _ format: StreamFormat) -> URL? {
        URL(string: "\(creds.server)/live/\(enc(creds.username))/\(enc(creds.password))/\(streamId).\(format.fileExtension)")
    }

    /// The host of an address however it was typed, in lower case.
    static func host(_ server: String) -> String {
        let s = server.trimmingCharacters(in: .whitespacesAndNewlines)
        return (URLComponents(string: s.contains("://") ? s : "http://" + s)?.host ?? s).lowercased()
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._*")

    private static func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }

    private static func trimSlashes(_ s: String) -> String {
        var s = Substring(s)
        while s.hasSuffix("/") { s.removeLast() }
        return String(s)
    }
}
