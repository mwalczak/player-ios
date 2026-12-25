import BunnyCore
import SwiftUI

/// Where a list of channels comes from.
enum ChannelSource: Hashable {
    case favorites, recent, all
    case list(String)
    case category(String)
    case search(String)
}

extension AppModel {
    func title(_ source: ChannelSource) -> String {
        switch source {
        case .favorites: "Favorites"
        case .recent: "Recently watched"
        case .all: "All channels"
        case .list(let id): library.library.lists.first { $0.id == id }?.name ?? "List"
        case .category(let id): browsable?.categories.first { $0.id == id }?.name ?? "Channels"
        case .search(let query): query
        }
    }

    func channels(_ source: ChannelSource) -> [Channel] {
        switch source {
        case .favorites: library.library.favorites
        case .recent: library.library.recent
        case .all: browsable?.channels ?? []
        case .list(let id): library.library.lists.first { $0.id == id }?.channels ?? []
        case .category(let id): browsable?.channels(in: id) ?? []
        case .search(let query): browsable?.search(query, limit: .max) ?? []
        }
    }
}

struct MainView: View {
    var body: some View {
        TabView {
            tab("Home", "house.fill") { HomeView() }
            tab("Live TV", "tv") { LiveView() }
            tab("Search", "magnifyingglass") { SearchView() }
            tab("Settings", "gearshape") { SettingsView() }
        }
    }

    private func tab(_ title: String, _ icon: String, @ViewBuilder content: () -> some View) -> some View {
        NavigationStack {
            content()
                .background(Color.background)
                .navigationTitle(title == "Home" ? "Bunny Player" : title)
                .navigationDestination(for: ChannelSource.self) { ChannelsView(source: $0) }
        }
        .tabItem { Label(title, systemImage: icon) }
    }
}

/// Favorites, lists, pinned categories and saved searches as tiles.
struct HomeView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let lib = app.library.library
        let pinned = app.browsable.map { lib.pinned(in: $0.categories) } ?? []
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 10)], spacing: 10) {
                Tile(source: .favorites, icon: "star.fill", empty: "Tap the star next to a channel to add it here")
                if !lib.recent.isEmpty { Tile(source: .recent, icon: "clock.arrow.circlepath") }
                if !lib.lists.isEmpty {
                    Section(header: SectionTitle("My lists")) { ForEach(lib.lists) { Tile(source: .list($0.id), icon: "list.bullet", empty: "Empty") } }
                }
                if !pinned.isEmpty {
                    Section(header: SectionTitle("Pinned categories")) { ForEach(pinned) { Tile(source: .category($0.id), icon: "pin.fill") } }
                }
                if !lib.savedSearches.isEmpty && app.browsable != nil {
                    Section(header: SectionTitle("Saved searches")) {
                        ForEach(lib.savedSearches, id: \.self) { Tile(source: .search($0), icon: "bookmark.fill", empty: "No channels match it right now") }
                    }
                }
            }
            .padding()
        }
        .refreshable { await app.sync.syncNow() }
    }
}

/// Tap to open, ▶ to start watching from the first channel.
private struct Tile: View {
    @Environment(AppModel.self) private var app
    let source: ChannelSource
    let icon: String
    var empty = "No channels right now"

    var body: some View {
        let channels = app.channels(source)
        let title = app.title(source)
        HStack(spacing: 0) {
            NavigationLink(value: source) {
                VStack(alignment: .leading, spacing: 8) {
                    Label { Text(title).font(.headline).lineLimit(1) } icon: { Image(systemName: icon).foregroundStyle(Color.accentColor) }
                    if channels.isEmpty {
                        Text(empty).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    } else {
                        HStack(spacing: 6) { ForEach(channels.prefix(4)) { ChannelLogo(address: $0.icon, size: 36) } }
                        Text(channels.count == 1 ? "1 channel" : "\(channels.count) channels").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { app.play(title, channels) } label: {
                Image(systemName: "play.fill").font(.title3).foregroundStyle(Color.accentColor).frame(width: 48, height: 88)
            }
            .buttonStyle(.plain)
            .disabled(channels.isEmpty)
            .opacity(channels.isEmpty ? 0.3 : 1)
            .accessibilityLabel("Play \(title)")
        }
        .padding(.leading, 16)
        .padding(.vertical, 12)
        .background(Color.card, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Categories, pinned ones first; typing narrows them down.
struct LiveView: View {
    @Environment(AppModel.self) private var app
    @State private var filter = ""

    var body: some View {
        WithCatalog { catalog in
            let pinned = app.library.library.pinned(in: catalog.categories)
            let terms = ChannelMatcher.words(filter)
            let shownPinned = pinned.filter { ChannelMatcher.matches($0.name, terms) }
            let shown = catalog.categories.filter { ChannelMatcher.matches($0.name, terms) }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 8)], spacing: 8) {
                    if !shownPinned.isEmpty {
                        Section(header: SectionTitle("Pinned")) {
                            ForEach(shownPinned) { card($0, catalog, pinned: true).id("pinned-\($0.id)") }
                        }
                    }
                    Section(header: SectionTitle("Categories")) {
                        if terms.isEmpty { row(.all, "All channels", catalog.channels.count, icon: "tv") }
                        ForEach(shown) { card($0, catalog, pinned: pinned.contains($0)) }
                    }
                }
                .padding()
            }
            .overlay { if !terms.isEmpty && shown.isEmpty { ContentUnavailableView.search(text: filter) } }
            .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter \(catalog.categories.count) categories")
            .refreshable { await app.loadCatalog(force: true) }
        }
    }

    private func card(_ category: BunnyCore.Category, _ catalog: Catalog, pinned: Bool) -> some View {
        row(.category(category.id), category.name, catalog.channels(in: category.id).count, icon: pinned ? "pin.fill" : nil)
            .contextMenu {
                Button { app.library.togglePinned(category) } label: { Label(pinned ? "Unpin" : "Pin to the top", systemImage: pinned ? "pin.slash" : "pin") }
            }
    }

    private func row(_ source: ChannelSource, _ name: String, _ count: Int, icon: String?) -> some View {
        NavigationLink(value: source) {
            HStack(spacing: 10) {
                if let icon { Image(systemName: icon).foregroundStyle(Color.accentColor) }
                Text(name).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Text("\(count)").font(.caption).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(Color.card, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

/// The channels of a category, list, search…
struct ChannelsView: View {
    @Environment(AppModel.self) private var app
    let source: ChannelSource
    @State private var filter = ""

    var body: some View {
        let all = app.channels(source)
        let terms = ChannelMatcher.words(filter)
        let shown = shown(all, terms)
        ScrollView {
            ChannelGrid(channels: shown) { app.play(app.title(source), shown, $0) }
        }
        .background(Color.background)
        .overlay {
            if shown.isEmpty {
                if terms.isEmpty { ContentUnavailableView("No channels here", systemImage: "tv.slash") } else { ContentUnavailableView.search(text: filter) }
            }
        }
        .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter \(all.count) channels")
        .navigationTitle(app.title(source))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // What's typed in All channels can be kept on Home; a kept one forgotten.
            if let query = savable {
                SaveSearchButton(query: query)
            }
            Button("Autoplay", systemImage: "arrow.triangle.2.circlepath") { app.autoplay(app.title(source), shown) }.disabled(shown.isEmpty)
        }
    }

    private func shown(_ all: [Channel], _ terms: [String]) -> [Channel] {
        if terms.isEmpty { return all }
        // The whole provider has its names prepared for searching.
        if source == .all { return app.browsable?.search(filter, limit: .max) ?? [] }
        return all.filter { ChannelMatcher.matches($0.name, terms) }
    }

    private var savable: String? {
        if case .search(let query) = source { return query }
        return source == .all && !filter.trimmingCharacters(in: .whitespaces).isEmpty ? filter : nil
    }
}

struct SaveSearchButton: View {
    @Environment(AppModel.self) private var app
    let query: String

    var body: some View {
        let saved = app.library.library.isSavedSearch(query)
        Button(saved ? "Forget this search" : "Save this search", systemImage: saved ? "bookmark.fill" : "bookmark") {
            app.library.toggleSavedSearch(query)
        }
    }
}

struct SearchView: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var results: [Channel] = []

    var body: some View {
        WithCatalog { catalog in
            let blank = query.trimmingCharacters(in: .whitespaces).isEmpty
            ScrollView {
                if blank {
                    VStack(alignment: .leading, spacing: 8) {
                        if !app.library.library.savedSearches.isEmpty { SectionTitle("Saved searches") }
                        ForEach(app.library.library.savedSearches, id: \.self) { saved in
                            Button { query = saved } label: { Label(saved, systemImage: "bookmark.fill").frame(maxWidth: .infinity, alignment: .leading) }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding()
                } else {
                    ChannelGrid(channels: results, subtitle: { catalog.category(of: $0)?.name }) { app.play("Search: \(query)", results, $0) }
                }
            }
            .overlay {
                if blank && app.library.library.savedSearches.isEmpty {
                    ContentUnavailableView("Search all channels", systemImage: "magnifyingglass", description: Text("Type a channel name, e.g. “sport” or “polsat”."))
                } else if !blank && results.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .task(id: query) {
                try? await Task.sleep(for: .milliseconds(200))
                if Task.isCancelled { return }
                let (text, found) = (query, await Task.detached { [query] in catalog.search(query) }.value)
                if text == query { results = found }
            }
            .toolbar { if !blank { SaveSearchButton(query: query) } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(catalog.channels.count) channels")
            .autocorrectionDisabled()
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var account: AccountInfo?
    @State private var confirmingSignOut = false

    var body: some View {
        @Bindable var settings = app.settings
        Form {
            Section("Account") {
                LabeledContent("Username", value: settings.credentials?.username ?? "")
                LabeledContent("Server", value: settings.credentials?.server ?? "")
                if let account {
                    if let expires = account.expiresAt { LabeledContent("Expires", value: Date(timeIntervalSince1970: Double(expires)).formatted(date: .abbreviated, time: .omitted)) }
                    LabeledContent("Streams in use", value: "\(account.activeConnections.map(String.init) ?? "?") of \(account.maxConnections.map(String.init) ?? "?")")
                }
                Button("Sign out", role: .destructive) { confirmingSignOut = true }
            }
            Section {
                LabeledContent("Status") {
                    if app.sync.busy { ProgressView() } else if let error = app.sync.error { Text(error).foregroundStyle(.red) } else if let last = app.sync.lastSynced {
                        Text("Saved, \(last.formatted(date: .omitted, time: .shortened))")
                    } else { Text("Not yet") }
                }
                if let code = app.sync.code { LabeledContent("Share code", value: formatShareCode(code)).textSelection(.enabled) }
                Button("Sync now") { Task { await app.sync.syncNow() } }
            } header: {
                Text("Sync")
            } footer: {
                Text("Favorites, lists, pins and playback settings are the same on every device with this login, Android too.")
            }
            Section("When a channel is off") {
                Toggle("Try other feeds of it first", isOn: $settings.playback.tryAlternates)
                Toggle("Then the next channel in the list", isOn: $settings.playback.nextInList)
                Toggle("Skip channels without sound", isOn: $settings.playback.skipSilent)
                Stepper("Give up after \(settings.playback.stallTimeoutSec) s of loading", value: $settings.playback.stallTimeoutSec, in: 5...60, step: 5)
            }
            Section("Playback") {
                Picker("Stream format", selection: $settings.playback.format) { ForEach(StreamFormat.allCases, id: \.self) { Text($0.label) } }
                Stepper("Autoplay: \(settings.autoplaySeconds) s per channel", value: $settings.autoplaySeconds, in: 10...600, step: 10)
            }
            Section {
                LabeledContent("Version", value: "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] ?? ""))")
            } footer: {
                Text("Plays with VLCKit by VideoLAN (LGPL 2.1).")
            }
        }
        .scrollContentBackground(.hidden)
        .task(id: settings.credentials) { if let creds = settings.credentials { account = try? await app.xtream.authenticate(creds) } }
        .confirmationDialog("Sign out?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { app.signOut() }
        } message: {
            Text("Your favorites and lists stay saved online and come back when you sign in again.")
        }
    }
}
