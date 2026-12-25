import Foundation

public struct Credentials: Equatable, Hashable, Codable, Sendable {
    public var server: String
    public var username: String
    public var password: String

    public init(server: String, username: String, password: String) {
        self.server = server
        self.username = username
        self.password = password
    }
}

public struct AccountInfo: Equatable, Sendable {
    public var status: String
    public var expiresAt: Int64?
    public var maxConnections: Int?
    public var activeConnections: Int?
    public var isTrial: Bool
}

public struct Category: Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A live channel. Favorites and lists keep a snapshot of it, so they show without the full
/// catalog. Written the same way as in the Android app (the setup is synced between them).
public struct Channel: Equatable, Hashable, Codable, Sendable, Identifiable {
    public var streamId: Int
    public var name: String
    public var icon: String?
    public var categoryId: String?
    public var epgChannelId: String?
    public var num: Int

    public var id: Int { streamId }

    public init(_ streamId: Int, _ name: String, icon: String? = nil, categoryId: String? = nil, epgChannelId: String? = nil, num: Int = 0) {
        self.streamId = streamId
        self.name = name
        self.icon = icon
        self.categoryId = categoryId
        self.epgChannelId = epgChannelId
        self.num = num
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        streamId = try c.decode(Int.self, forKey: .streamId)
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        categoryId = try c.decodeIfPresent(String.self, forKey: .categoryId)
        epgChannelId = try c.decodeIfPresent(String.self, forKey: .epgChannelId)
        num = try c.decodeIfPresent(Int.self, forKey: .num) ?? 0
    }

    private enum CodingKeys: String, CodingKey { case streamId, name, icon, categoryId, epgChannelId, num }
}

public struct EpgEntry: Equatable, Sendable {
    public var title: String
    public var description: String
    /// Seconds since the epoch.
    public var start: Int64
    public var end: Int64

    public init(title: String, description: String, start: Int64, end: Int64) {
        self.title = title
        self.description = description
        self.start = start
        self.end = end
    }
}

public enum StreamFormat: String, CaseIterable, Sendable {
    case ts = "TS"
    case hls = "HLS"

    public var fileExtension: String { self == .ts ? "ts" : "m3u8" }
    public var label: String { self == .ts ? "MPEG-TS (.ts)" : "HLS (.m3u8)" }
}

public struct PlaybackSettings: Equatable, Sendable {
    public var format: StreamFormat = .ts
    /// When a channel fails, first try other feeds of the same channel ("ESPN HD" -> "ESPN FHD").
    public var tryAlternates = true
    /// If no other feed works, move on to the next channel in the list being watched.
    public var nextInList = true
    /// How long the picture may stand still before the channel counts as off.
    public var stallTimeoutSec = 15
    /// A channel without any sound ("temporarily unavailable" screens) counts as off.
    public var skipSilent = true

    public init() {}
}

/// An error with a message meant for people.
public struct AppError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
