import Foundation
import Observation

public final class Catalog: @unchecked Sendable, Equatable {
    public let categories: [Category]
    /// Every row the server sent; the same stream can be in several categories.
    public let allRows: [Channel]
    public let loadedAt: Date
    /// Each channel once.
    public let channels: [Channel]
    private let byCategory: [String: [Channel]]
    private let keys: [[UInt8]]
    private let positions: [Int: Int]

    // Names without country and quality, worked out once (from a background thread) when first needed.
    private let lock = NSLock()
    private var baseNames: [String]?

    public init(categories: [Category], allRows: [Channel], loadedAt: Date) {
        self.categories = categories
        self.allRows = allRows
        self.loadedAt = loadedAt
        channels = Self.distinct(allRows)
        byCategory = Dictionary(grouping: allRows) { $0.categoryId ?? "" }.mapValues(Self.distinct)
        keys = channels.map { Array(ChannelMatcher.searchKey($0.name).utf8) }
        positions = Dictionary(uniqueKeysWithValues: channels.enumerated().map { ($1.streamId, $0) })
    }

    public static func == (a: Catalog, b: Catalog) -> Bool { a === b }

    public func channel(_ streamId: Int) -> Channel? { positions[streamId].map { channels[$0] } }

    public func channels(in categoryId: String) -> [Channel] { byCategory[categoryId] ?? [] }

    public func category(of channel: Channel) -> Category? { categories.first { $0.id == channel.categoryId } }

    public var emptyCategories: [Category] { categories.filter { byCategory[$0.id]?.isEmpty ?? true } }

    /// Channels with every word of [query] in their name, in any order, accents ignored.
    public func search(_ query: String, limit: Int = 500) -> [Channel] {
        let terms = ChannelMatcher.words(query).map { Array($0.utf8) }
        if terms.isEmpty { return [] }
        var found: [Channel] = []
        for (i, key) in keys.enumerated() where terms.allSatisfy({ Self.contains(key, $0) }) {
            found.append(channels[i])
            if found.count == limit { break }
        }
        return found
    }

    /// Other feeds of the same channel, those in its category first.
    public func alternates(for channel: Channel) -> [Channel] {
        let key = ChannelMatcher.baseName(channel.name)
        let same = names().enumerated().filter { $1 == key }.map { channels[$0.offset] }.filter { $0.streamId != channel.streamId }
        return same.enumerated().sorted { a, b in
            let (inA, inB) = (a.element.categoryId == channel.categoryId, b.element.categoryId == channel.categoryId)
            if inA != inB { return inA }
            return a.element.num != b.element.num ? a.element.num < b.element.num : a.offset < b.offset
        }.map(\.element)
    }

    /// Channels with a name like [channel]'s that aren't its other feeds, to pick from by hand.
    public func similar(to channel: Channel, limit: Int = 30) -> [Channel] {
        let key = ChannelMatcher.baseName(channel.name)
        let words = key.split(separator: " ")
        if words.isEmpty { return [] }
        var found: [Channel] = []
        for (i, name) in names().enumerated() where name != key && channels[i].streamId != channel.streamId {
            let theirs = name.split(separator: " ")
            guard theirs.count <= words.count + 2, words.allSatisfy(theirs.contains) else { continue }
            found.append(channels[i])
            if found.count == limit { break }
        }
        return found
    }

    /// Without the categories named in [hidden] and the channels found only in them.
    public func without(hidden: [String]) -> Catalog {
        let names = Set(hidden)
        let ids = Set(categories.filter { names.contains($0.name) }.map(\.id))
        if ids.isEmpty { return self }
        return Catalog(
            categories: categories.filter { !ids.contains($0.id) },
            allRows: allRows.filter { !ids.contains($0.categoryId ?? "") },
            loadedAt: loadedAt
        )
    }

    /// [base] plus the rows of [extra] it lacks (same stream in the same category), in order.
    static func merge(_ base: [Channel], _ extra: [Channel]) -> [Channel] {
        struct Row: Hashable { let stream: Int; let category: String? }
        var seen = Set(base.map { Row(stream: $0.streamId, category: $0.categoryId) })
        return base + extra.filter { seen.insert(Row(stream: $0.streamId, category: $0.categoryId)).inserted }
    }

    private func names() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if let baseNames { return baseNames }
        let names = channels.map { ChannelMatcher.baseName($0.name) }
        baseNames = names
        return names
    }

    private static func distinct(_ list: [Channel]) -> [Channel] {
        var seen = Set<Int>()
        return list.filter { seen.insert($0.streamId).inserted }
    }

    private static func contains(_ text: [UInt8], _ term: [UInt8]) -> Bool {
        if term.count > text.count { return false }
        return text.withUnsafeBytes { t in
            term.withUnsafeBytes { q in memmem(t.baseAddress!, t.count, q.baseAddress!, q.count) != nil }
        }
    }
}

/// The channel list in memory, backed by a cache on disk so the app opens at once; fetched again
/// when the cache is over 12 hours old.
@MainActor
@Observable
public final class CatalogRepository {
    public enum State: Equatable {
        case idle
        case loading
        case ready(Catalog, refreshing: Bool)
        case failed(String)
    }

    public private(set) var state: State = .idle
    @ObservationIgnored private let client: XtreamClient
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var running: Task<Void, Never>?

    public init(client: XtreamClient, directory: URL) {
        self.client = client
        self.directory = directory
    }

    public var catalog: Catalog? { if case .ready(let c, _) = state { return c } else { return nil } }

    public func load(_ creds: Credentials, force: Bool = false) async {
        // One at a time: whoever comes second waits for the first, then looks at what's there.
        while let running { await running.value }
        let task = Task {
            await self.step(creds, force: force)
            self.running = nil
        }
        running = task
        await task.value
    }

    public func clear(_ creds: Credentials?) {
        state = .idle
        if let creds { for name in ["categories", "channels"] { try? FileManager.default.removeItem(at: file(creds, name)) } }
    }

    private func step(_ creds: Credentials, force: Bool) async {
        if catalog != nil && !force { return }
        let (categoriesFile, channelsFile) = (file(creds, "categories"), file(creds, "channels"))
        if catalog == nil, let cached = await Task.detached(operation: { Self.read(categoriesFile, channelsFile) }).value {
            state = .ready(cached, refreshing: false)
            if !force && Date().timeIntervalSince(cached.loadedAt) < 12 * 3600 { return }
        }
        let shown = catalog
        state = shown.map { .ready($0, refreshing: true) } ?? .loading
        do {
            let client = client
            let loaded = try await Task.detached { () -> Catalog in
                async let c = client.categories(creds)
                async let s = client.streams(creds)
                let (rawCategories, rawStreams) = try await (c, s)
                var catalog = Catalog(categories: XtreamParser.parseCategories(rawCategories), allRows: XtreamParser.parseLiveStreams(rawStreams), loadedAt: Date())
                // Some panels cap the "all channels" answer; categories that come back empty give it
                // away. Those answer in full when asked category by category.
                if !catalog.emptyCategories.isEmpty { catalog = await Self.perCategory(client, creds, catalog) }
                if !catalog.channels.isEmpty {
                    try? rawCategories.write(to: categoriesFile, options: .atomic)
                    try? JSONEncoder().encode(catalog.allRows).write(to: channelsFile, options: .atomic)
                }
                return catalog
            }.value
            // An empty answer is a hiccup, not a reason to wipe a working list.
            state = .ready(loaded.channels.isEmpty ? shown ?? loaded : loaded, refreshing: false)
        } catch {
            state = shown.map { .ready($0, refreshing: false) } ?? .failed(error.localizedDescription)
        }
    }

    private nonisolated static func perCategory(_ client: XtreamClient, _ creds: Credentials, _ catalog: Catalog) async -> Catalog {
        var answers = [Int: [Channel]]()
        await withTaskGroup(of: (Int, [Channel]).self) { group in
            var next = 0
            func add() {
                guard next < catalog.categories.count else { return }
                let (i, id) = (next, catalog.categories[next].id)
                next += 1
                group.addTask { (i, (try? await client.streams(creds, categoryId: id)).map(XtreamParser.parseLiveStreams) ?? []) }
            }
            for _ in 0..<8 { add() }
            for await (i, channels) in group {
                answers[i] = channels
                add()
            }
        }
        let extra = catalog.categories.indices.flatMap { answers[$0] ?? [] }
        return Catalog(categories: catalog.categories, allRows: Catalog.merge(catalog.allRows, extra), loadedAt: catalog.loadedAt)
    }

    private nonisolated static func read(_ categories: URL, _ channels: URL) -> Catalog? {
        guard let rawCategories = try? Data(contentsOf: categories), let rawChannels = try? Data(contentsOf: channels),
              let list = try? JSONDecoder().decode([Channel].self, from: rawChannels), !list.isEmpty else { return nil }
        let saved = (try? FileManager.default.attributesOfItem(atPath: channels.path)[.modificationDate]) as? Date
        return Catalog(categories: XtreamParser.parseCategories(rawCategories), allRows: list, loadedAt: saved ?? .distantPast)
    }

    private func file(_ creds: Credentials, _ name: String) -> URL {
        let account = SyncKey.hex(SyncKey.sha256(Data("\(creds.server.lowercased())|\(creds.username)".utf8))).prefix(12)
        return directory.appendingPathComponent("catalog_\(account)_\(name).json")
    }
}
