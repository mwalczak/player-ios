import AVFoundation
import BunnyCore
import SwiftUI

@main
struct BunnyPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .tint(Color("AccentColor"))
                .preferredColorScheme(.dark)
        }
        .onChange(of: phase) { _, phase in
            // Favorites and settings from other devices, kept up to date while the app is open.
            if phase == .active { app.sync.resume() } else if phase == .background { app.sync.pause() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Which way up the screen may be: the player keeps a phone in landscape.
    static var orientations: UIInterfaceOrientationMask = .allButUpsideDown

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Sound also with the ring switch on silent, like any video app.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .phone ? Self.orientations : .all
    }

    static func allow(_ mask: UIInterfaceOrientationMask) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        orientations = mask
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.windows.forEach { $0.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        }
    }
}

/// The app's parts, put together.
@MainActor
@Observable
final class AppModel {
    let settings: SettingsStore
    let library: LibraryStore
    let catalog: CatalogRepository
    let sync: SyncManager
    let xtream: XtreamClient
    let vlc = VLCEngine()

    /// What the player is showing; nil when it's closed.
    var queue: PlaybackQueue?
    var playerClosed = Date.distantPast
    /// The channel list without hidden categories.
    private(set) var browsable: Catalog?

    init() {
        let files = FileManager.default
        var directory = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var caches = files.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        var defaults = UserDefaults.standard
        var secrets: SecretStore = Keychain()
        var syncURL = URL(string: "https://bunny.walczaki.com")!
        #if DEBUG
        // UI tests: a clean app talking to a server of their own, never to the real one.
        if let server = ProcessInfo.processInfo.environment["BUNNY_TEST_SERVER"], let url = URL(string: server) {
            directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            caches = directory
            defaults = UserDefaults(suiteName: UUID().uuidString)!
            secrets = MemorySecrets()
            syncURL = url
        }
        #endif
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        let http = HTTPClient()
        settings = SettingsStore(secrets: secrets, defaults: defaults)
        settings.loadDeviceSettings()
        library = LibraryStore(directory: directory)
        xtream = XtreamClient(http)
        catalog = CatalogRepository(client: xtream, directory: caches)
        sync = SyncManager(http: http, baseURL: syncURL, device: Self.deviceName, settings: settings, library: library, defaults: defaults)
    }

    func signIn(_ creds: Credentials) async throws {
        _ = try await xtream.authenticate(creds)
        settings.signIn(creds)
        sync.loginChanged()
    }

    func signOut() {
        queue = nil
        catalog.clear(settings.credentials)
        browsable = nil
        settings.signOut()
        sync.loginChanged()
        // They belong to the login (and are saved online for it).
        library.replace(Library())
    }

    func loadCatalog(force: Bool = false) async {
        if let creds = settings.credentials { await catalog.load(creds, force: force) }
    }

    /// After the channel list or what's hidden changed.
    func refreshBrowsable() async {
        guard let all = catalog.catalog else { return browsable = nil }
        let hidden = library.library.hiddenCategories
        let visible = hidden.isEmpty ? all : await Task.detached { all.without(hidden: hidden) }.value
        if !Task.isCancelled { browsable = visible }
    }

    func play(_ title: String, _ channels: [Channel], _ index: Int = 0, autoplay: Bool = false) {
        guard channels.indices.contains(index) else { return }
        queue = PlaybackQueue(title: title, channels: channels, index: index, autoplay: autoplay)
    }

    /// Autoplay through [channels] from the one watched last, if it's there.
    func autoplay(_ title: String, _ channels: [Channel]) {
        let start = library.library.recent.lazy.compactMap { w in channels.firstIndex { $0.streamId == w.streamId } }.first ?? 0
        play(title, channels, start, autoplay: true)
    }

    func usage() async -> (active: Int, max: Int)? {
        guard let creds = settings.credentials else { return nil }
        let account = Task { try? await xtream.authenticate(creds) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            account.cancel()
        }
        defer { timeout.cancel() }
        return await account.value.map { ($0.activeConnections ?? 0, $0.maxConnections ?? 0) }
    }

    func playerServices(_ creds: Credentials) -> PlayerServices {
        PlayerServices(
            streamURL: { [settings] in ServerUrls.liveStream(creds, $0.streamId, settings.playback.format) },
            probe: { [settings] channel in
                guard let url = ServerUrls.liveStream(creds, channel.streamId, settings.playback.format) else { return nil }
                var request = URLRequest(url: url, timeoutInterval: 8)
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                // Only the answer's status; the stream itself is dropped at once.
                guard let (bytes, response) = try? await URLSession.shared.bytes(for: request) else { return nil }
                bytes.task.cancel()
                return (response as? HTTPURLResponse)?.statusCode
            },
            usage: { [weak self] in await self?.usage() },
            alternates: { [weak self] channel in
                guard let all = self?.catalog.catalog else { return [] }
                return await Task.detached { all.alternates(for: channel) }.value
            },
            guide: { [xtream] channel in
                let now = Int64(Date().timeIntervalSince1970)
                return ((try? await xtream.shortEpg(creds, channel.streamId)) ?? []).filter { $0.end > now }
            },
            watched: { [weak self] in self?.library.addRecent($0) }
        )
    }

    /// "iPhone (iPhone17,1)": tells devices apart in the setup's history.
    private static var deviceName: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return "\(UIDevice.current.model) (\(machine))"
    }
}

/// The login in the device's keychain.
@MainActor
final class Keychain: SecretStore {
    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.mwalczak.bunnyplayer", kSecAttrAccount: name]
    }

    func read(_ name: String) -> Data? {
        var result: AnyObject?
        let q = query(name).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        return SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess ? result as? Data : nil
    }

    func write(_ name: String, _ value: Data?) {
        SecItemDelete(query(name) as CFDictionary)
        guard let value else { return }
        let item = query(name).merging([kSecValueData: value, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock]) { $1 }
        SecItemAdd(item as CFDictionary, nil)
    }
}
