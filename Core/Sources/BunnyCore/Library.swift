import Foundation
import Observation

public struct UserList: Equatable, Codable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var channels: [Channel]

    public init(id: String, name: String, channels: [Channel] = []) {
        self.id = id
        self.name = name
        self.channels = channels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        channels = try c.decodeIfPresent([Channel].self, forKey: .channels) ?? []
    }

    private enum CodingKeys: String, CodingKey { case id, name, channels }
}

/// Favorites, lists, pins and saved searches: the same JSON as in the Android app, which it's
/// synced with. Fields this version doesn't know are kept as they came.
public struct Library: Equatable, Codable, Sendable {
    public var favorites: [Channel] = []
    public var lists: [UserList] = []
    public var recent: [Channel] = []
    /// Category ids at the top of Live TV, in pin order.
    public var pinnedCategories: [String] = []
    /// Name of each pinned category (by id). The provider renumbers its categories, so names are
    /// what identifies them (see `fitPinned`).
    public var pinnedNames: [String: String] = [:]
    /// Names of the categories left out of Live TV and Search.
    public var hiddenCategories: [String] = []
    /// Channel searches kept to come back to, shown on Home.
    public var savedSearches: [String] = []
    var others: [String: JSONValue] = [:]

    public init() {}

    private static let known: Set<String> = ["favorites", "lists", "recent", "pinnedCategories", "pinnedNames", "hiddenCategories", "savedSearches"]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        favorites = try c.decodeIfPresent([Channel].self, forKey: AnyKey("favorites")) ?? []
        lists = try c.decodeIfPresent([UserList].self, forKey: AnyKey("lists")) ?? []
        recent = try c.decodeIfPresent([Channel].self, forKey: AnyKey("recent")) ?? []
        pinnedCategories = try c.decodeIfPresent([String].self, forKey: AnyKey("pinnedCategories")) ?? []
        pinnedNames = try c.decodeIfPresent([String: String].self, forKey: AnyKey("pinnedNames")) ?? [:]
        hiddenCategories = try c.decodeIfPresent([String].self, forKey: AnyKey("hiddenCategories")) ?? []
        savedSearches = try c.decodeIfPresent([String].self, forKey: AnyKey("savedSearches")) ?? []
        others = try c.others(than: Self.known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in others { try c.encode(value, forKey: AnyKey(key)) }
        try c.encode(favorites, forKey: AnyKey("favorites"))
        try c.encode(lists, forKey: AnyKey("lists"))
        try c.encode(recent, forKey: AnyKey("recent"))
        try c.encode(pinnedCategories, forKey: AnyKey("pinnedCategories"))
        try c.encode(pinnedNames, forKey: AnyKey("pinnedNames"))
        try c.encode(hiddenCategories, forKey: AnyKey("hiddenCategories"))
        try c.encode(savedSearches, forKey: AnyKey("savedSearches"))
    }

    public func isFavorite(_ streamId: Int) -> Bool { favorites.contains { $0.streamId == streamId } }

    /// Nothing worth saving (what was watched lately doesn't count, it isn't synced).
    var isEmpty: Bool { favorites.isEmpty && lists.isEmpty && pinnedCategories.isEmpty && savedSearches.isEmpty }

    /// Pinned categories as they are in [categories]: found by name, by id for old pins without one.
    public func pinned(in categories: [Category]) -> [Category] {
        let byName = Dictionary(grouping: categories, by: \.name)
        let byId = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<Category>()
        return pinnedCategories.compactMap { id -> Category? in
            guard let name = pinnedNames[id] else { return byId[id] }
            return byName[name].flatMap { same in same.first { $0.id == id } ?? same.first }
        }.filter { seen.insert($0).inserted }
    }

    /// Pins pointed at the current ids, dropping those whose category is gone.
    func fitPinned(_ categories: [Category]) -> Library {
        let pinned = pinned(in: categories)
        var fitted = self
        fitted.pinnedCategories = pinned.map(\.id)
        fitted.pinnedNames = Dictionary(pinned.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return fitted
    }

    /// The same search however it was typed (case, accents, spaces, word order aside).
    private static func identity(_ query: String) -> [String] { ChannelMatcher.words(query).sorted() }

    public func isSavedSearch(_ query: String) -> Bool {
        let id = Self.identity(query)
        return !id.isEmpty && savedSearches.contains { Self.identity($0) == id }
    }

    mutating func toggleSavedSearch(_ query: String) {
        let text = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if text.isEmpty { return }
        let id = Self.identity(text)
        if isSavedSearch(text) { savedSearches.removeAll { Self.identity($0) == id } } else { savedSearches.append(text) }
    }

    /// Points channels at this account's catalog: same stream id with the same name, otherwise the
    /// channel with the same name. Those that can't be found stay as they are.
    func remapped(to channels: [Channel]) -> Library {
        if channels.isEmpty { return self }
        let byId = Dictionary(channels.map { ($0.streamId, $0) }, uniquingKeysWith: { a, _ in a })
        let byName = Dictionary(channels.map { (Self.nameKey($0), $0) }, uniquingKeysWith: { a, _ in a })
        func fix(_ list: [Channel]) -> [Channel] {
            var seen = Set<Int>()
            return list.map { ch in
                let same = byId[ch.streamId]
                if let same, Self.nameKey(same) == Self.nameKey(ch) { return same }
                return byName[Self.nameKey(ch)] ?? same ?? ch
            }.filter { seen.insert($0.streamId).inserted }
        }
        var result = self
        result.favorites = fix(favorites)
        for i in result.lists.indices { result.lists[i].channels = fix(lists[i].channels) }
        return result
    }

    private static func nameKey(_ channel: Channel) -> String {
        ChannelMatcher.searchKey(channel.name.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// This one plus what [other] has more, without duplicates.
    func merged(with other: Library) -> Library {
        var result = self
        let mine = Set(favorites.map(\.streamId))
        result.favorites += other.favorites.filter { !mine.contains($0.streamId) }
        for incoming in other.lists {
            if let i = result.lists.firstIndex(where: { $0.name.lowercased() == incoming.name.lowercased() }) {
                let ids = Set(result.lists[i].channels.map(\.streamId))
                result.lists[i].channels += incoming.channels.filter { !ids.contains($0.streamId) }
            } else {
                // A fresh id, so it can't collide with one of ours.
                result.lists.append(UserList(id: UUID().uuidString.lowercased(), name: incoming.name, channels: incoming.channels))
            }
        }
        result.pinnedCategories += other.pinnedCategories.filter { !pinnedCategories.contains($0) }
        result.pinnedNames = other.pinnedNames.merging(pinnedNames) { _, mine in mine }
        result.hiddenCategories += other.hiddenCategories.filter { !hiddenCategories.contains($0) }
        result.savedSearches += other.savedSearches.filter { !isSavedSearch($0) }
        return result
    }
}

/// Favorites, lists, pins and recently watched, kept as a small JSON file.
@MainActor
@Observable
public final class LibraryStore {
    public private(set) var library: Library
    /// Called after every change.
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let file: URL

    public init(directory: URL) {
        file = directory.appendingPathComponent("library.json")
        library = (try? JSONDecoder().decode(Library.self, from: Data(contentsOf: file))) ?? Library()
    }

    public func toggleFavorite(_ channel: Channel) {
        update { lib in
            if lib.isFavorite(channel.streamId) { lib.favorites.removeAll { $0.streamId == channel.streamId } } else { lib.favorites.append(channel) }
        }
    }

    public func addRecent(_ channel: Channel) {
        update { lib in lib.recent = Array(([channel] + lib.recent.filter { $0.streamId != channel.streamId }).prefix(30)) }
    }

    public func togglePinned(_ category: Category) {
        update { lib in
            let pins = lib.pinnedCategories.filter { id in lib.pinnedNames[id].map { $0 == category.name } ?? (id == category.id) }
            if pins.isEmpty {
                lib.pinnedCategories = lib.pinnedCategories.filter { $0 != category.id } + [category.id]
                lib.pinnedNames[category.id] = category.name
            } else {
                lib.pinnedCategories.removeAll(where: pins.contains)
                pins.forEach { lib.pinnedNames[$0] = nil }
            }
        }
    }

    public func toggleSavedSearch(_ query: String) { update { $0.toggleSavedSearch(query) } }

    /// Keeps favorites, lists and pins on the same things after the provider renumbered its catalog.
    public func fit(to catalog: Catalog) async {
        let before = library
        let fitted = await Task.detached { before.fitPinned(catalog.categories).remapped(to: catalog.channels) }.value
        // Changed meanwhile: whoever asked asks again for that.
        if library == before { update { $0 = fitted } }
    }

    public func replace(_ library: Library) { update { $0 = library } }

    private func update(_ change: (inout Library) -> Void) {
        var changed = library
        change(&changed)
        if changed == library { return }
        library = changed
        if let data = try? JSONEncoder().encode(changed) { try? data.write(to: file, options: .atomic) }
        onChange?()
    }
}
