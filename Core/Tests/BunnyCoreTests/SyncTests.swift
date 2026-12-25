import XCTest
@testable import BunnyCore

final class SyncTests: XCTestCase {
    func testKeyIsWorkedOutLikeOnAndroid() {
        XCTAssertEqual(
            SyncKey.hex(SyncKey.pbkdf2(Data("passwd".utf8), salt: Data("salt".utf8), iterations: 1)),
            "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc"
        )
        // Worked out separately (Python's hashlib) from "mybunny.tv\njohn\nsecret".
        let key = SyncKey.forLogin(Credentials(server: "http://mybunny.tv:8080", username: "john", password: "secret"))
        XCTAssertEqual(key, "6c92318ec2e1b87e9cce1d6a6db841a5bd53b2565d4fefebb7966038dc5f6f62")
        XCTAssertEqual(key, SyncKey.forLogin(Credentials(server: "https://MyBunny.tv/", username: " john ", password: "secret")))
        XCTAssertNotEqual(key, SyncKey.forLogin(Credentials(server: "http://mybunny.tv", username: "john", password: "other")))
        XCTAssertEqual(formatShareCode("ABCDEFGH"), "ABCD-EFGH")
    }

    /// One device: its own files and settings.
    @MainActor
    private final class Device {
        let library: LibraryStore
        let settings: SettingsStore
        let sync: SyncManager

        init(_ server: FakeSyncServer, _ creds: Credentials) {
            let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
            library = LibraryStore(directory: temporaryDirectory())
            settings = SettingsStore(secrets: MemorySecrets(), defaults: defaults)
            settings.signIn(creds)
            sync = SyncManager(http: server, baseURL: URL(string: "https://sync.test")!, device: "iPhone Żółw", settings: settings, library: library, defaults: defaults)
            sync.uploadDelay = 0.01
        }
        var favorites: [Int] { library.library.favorites.map(\.streamId) }
    }

    private let alice = Credentials(server: "http://mybunny.tv", username: "alice", password: "a")
    private let bob = Credentials(server: "http://mybunny.tv", username: "bob", password: "b")

    /// A setup as the Android app saves it: defaults left out, and things this app doesn't know.
    private let fromAndroid = """
    {"library":{"favorites":[{"streamId":1,"name":"TVN","num":3}],"lists":[{"id":"l1","name":"Sport","channels":[{"streamId":7,"name":"Eleven"}]}],
    "pinnedCategories":["5"],"pinnedNames":{"5":"Poland"},"savedSearches":["tnt sport"],"fromTheFuture":{"a":[1,2.5,null,true]}},
    "format":"HLS","tryAlternates":false,"nextInList":true,"stallTimeoutSec":20,"epgEnabled":true,"epgUrl":"http://guide","epgSources":["pl"],"epgWifiOnly":false,"newSetting":7}
    """

    @MainActor
    func testAFreshInstallTakesWhatsSavedAndUploadsNothing() async throws {
        let server = FakeSyncServer()
        server.put(alice, fromAndroid)
        let phone = Device(server, alice)
        await phone.sync.syncNow()
        XCTAssertNil(phone.sync.error)
        XCTAssertEqual(phone.favorites, [1])
        XCTAssertEqual(phone.library.library.lists.map(\.name), ["Sport"])
        XCTAssertEqual(phone.library.library.pinnedNames, ["5": "Poland"])
        XCTAssertEqual(phone.library.library.savedSearches, ["tnt sport"])
        XCTAssertEqual(phone.settings.playback.format, .hls)
        XCTAssertEqual(phone.settings.playback.stallTimeoutSec, 20)
        XCTAssertFalse(phone.settings.playback.tryAlternates)
        XCTAssertEqual(phone.sync.code, "ABCDEFGH")

        await phone.sync.syncNow()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(server.uploads, 0)
    }

    @MainActor
    func testAChangeHereKeepsWhatOnlyAndroidKnows() async throws {
        let server = FakeSyncServer()
        server.put(alice, fromAndroid)
        let phone = Device(server, alice)
        await phone.sync.syncNow()

        phone.library.toggleFavorite(Channel(2, "TVP1"))
        phone.library.addRecent(Channel(9, "Watched"))
        await eventually("the change is uploaded") { server.uploads == 1 && !phone.sync.busy }

        let before = try JSONSerialization.jsonObject(with: Data(fromAndroid.utf8)) as! [String: Any]
        let after = server.data(alice)!
        for (key, value) in before where key != "library" {
            XCTAssertEqual(after[key] as? NSObject, value as? NSObject, key)
        }
        let library = server.library(alice)
        XCTAssertEqual(library["fromTheFuture"] as? NSObject, (before["library"] as! [String: Any])["fromTheFuture"] as? NSObject)
        XCTAssertEqual((library["favorites"] as! [[String: Any]]).map { $0["streamId"] as! Int }, [1, 2])
        XCTAssertEqual((library["recent"] as? [Any])?.count ?? 0, 0, "what was watched stays on the device")

        // And nothing more goes up without a change.
        await phone.sync.syncNow()
        XCTAssertEqual(server.uploads, 1)
    }

    @MainActor
    func testTheFirstDeviceSavesWhatAndroidCanRead() async {
        let server = FakeSyncServer()
        let phone = Device(server, alice)
        phone.library.toggleFavorite(Channel(1, "TVN"))
        await phone.sync.syncNow()
        let data = server.data(alice)!
        // Fields the Android app has no defaults for.
        for key in ["library", "format", "tryAlternates", "nextInList", "stallTimeoutSec", "epgEnabled", "epgUrl"] { XCTAssertNotNil(data[key], key) }
    }

    @MainActor
    func testChangesOnTwoDevicesAreBothKept() async {
        let server = FakeSyncServer()
        server.put(alice, fromAndroid)
        let phone = Device(server, alice)
        await phone.sync.syncNow()

        server.offline = true
        phone.library.toggleFavorite(Channel(2, "TVP1"))
        await eventually("the upload fails") { phone.sync.error != nil }
        server.offline = false
        server.put(alice, fromAndroid.replacingOccurrences(of: #"{"streamId":1,"name":"TVN","num":3}"#, with: #"{"streamId":1,"name":"TVN","num":3},{"streamId":3,"name":"Polsat"}"#))
        await phone.sync.syncNow()
        XCTAssertNil(phone.sync.error)
        XCTAssertEqual(phone.favorites, [1, 3, 2])
        XCTAssertEqual((server.library(alice)["favorites"] as! [Any]).count, 3)
    }

    @MainActor
    func testAnotherLoginDoesntGetThisOnesSetup() async {
        let server = FakeSyncServer()
        server.put(alice, fromAndroid)
        server.put(bob, fromAndroid.replacingOccurrences(of: "TVN", with: "BBC"))
        let phone = Device(server, alice)
        await phone.sync.syncNow()

        phone.settings.signOut()
        phone.library.replace(Library())
        phone.settings.signIn(bob)
        phone.sync.loginChanged()
        await eventually("Bob's setup arrives") { phone.library.library.favorites.map(\.name) == ["BBC"] }
        XCTAssertEqual(server.uploads, 0)
        XCTAssertEqual((server.library(alice)["favorites"] as! [[String: Any]])[0]["name"] as? String, "TVN")
    }

    /// Against the real server program, when one runs (see README): BUNNY_SYNC_URL=http://127.0.0.1:8080
    @MainActor
    func testWithTheRealServer() async throws {
        guard let address = ProcessInfo.processInfo.environment["BUNNY_SYNC_URL"], let url = URL(string: address) else { throw XCTSkip("no server") }
        let creds = Credentials(server: "http://test", username: UUID().uuidString, password: "p")
        func device() -> (LibraryStore, SyncManager) {
            let defaults = UserDefaults(suiteName: UUID().uuidString)!
            let library = LibraryStore(directory: temporaryDirectory())
            let settings = SettingsStore(secrets: MemorySecrets(), defaults: defaults)
            settings.signIn(creds)
            let sync = SyncManager(http: HTTPClient(), baseURL: url, device: "test", settings: settings, library: library, defaults: defaults)
            sync.uploadDelay = 0.01
            return (library, sync)
        }
        let (phone, phoneSync) = device()
        phone.toggleFavorite(Channel(1, "TVN"))
        await phoneSync.syncNow()
        XCTAssertNil(phoneSync.error)
        XCTAssertEqual(phoneSync.code?.count, 8)

        let (tablet, tabletSync) = device()
        await tabletSync.syncNow()
        XCTAssertEqual(tablet.library.favorites.map(\.name), ["TVN"])
        tablet.toggleFavorite(Channel(2, "Żółw"))
        await eventually("it's saved") { !tabletSync.busy && tabletSync.lastSynced != nil }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await phoneSync.syncNow()
        XCTAssertNil(phoneSync.error)
        XCTAssertEqual(phone.library.favorites.map(\.name), ["TVN", "Żółw"])
    }

    // --- Library ---

    func testMergeAddsWhatsNewAndKeepsMineFirst() {
        var mine = Library()
        mine.favorites = [Channel(1, "TVN")]
        mine.lists = [UserList(id: "m", name: "Sport", channels: [Channel(2, "Polsat Sport")])]
        mine.pinnedCategories = ["5"]
        mine.savedSearches = ["tnt sport"]
        var theirs = Library()
        theirs.favorites = [Channel(3, "TVP1"), Channel(1, "TVN")]
        theirs.lists = [
            UserList(id: "t1", name: "sport", channels: [Channel(2, "Polsat Sport"), Channel(4, "Eleven")]),
            UserList(id: "t2", name: "News", channels: [Channel(5, "TVN24")]),
        ]
        theirs.pinnedCategories = ["5", "7"]
        theirs.savedSearches = ["Sport TNT", "eleven"]
        let merged = mine.merged(with: theirs)
        XCTAssertEqual(merged.favorites.map(\.streamId), [1, 3])
        XCTAssertEqual(merged.lists.map(\.name), ["Sport", "News"])
        XCTAssertEqual(merged.lists[0].channels.map(\.streamId), [2, 4])
        XCTAssertEqual(merged.pinnedCategories, ["5", "7"])
        XCTAssertEqual(merged.savedSearches, ["tnt sport", "eleven"])
    }

    func testPinsAndFavoritesFollowNamesWhenTheProviderRenumbers() {
        var lib = Library()
        lib.pinnedCategories = ["83", "40", "999"]
        lib.pinnedNames = ["83": "Poland", "40": "UK Sports"]
        lib.favorites = [Channel(1, "PL: TVN HD"), Channel(200, "PL: TVP 1"), Channel(7, "Unknown")]
        let now = [Category(id: "40", name: "UK Sports"), Category(id: "82", name: "Poland"), Category(id: "83", name: "Portugal")]
        XCTAssertEqual(lib.pinned(in: now).map(\.name), ["Poland", "UK Sports"])
        let fitted = lib.fitPinned(now).remapped(to: [Channel(100, "PL: TVN HD"), Channel(200, "PL: TVP 1")])
        XCTAssertEqual(fitted.pinnedCategories, ["82", "40"])
        XCTAssertEqual(fitted.pinnedNames, ["82": "Poland", "40": "UK Sports"])
        XCTAssertEqual(fitted.favorites.map(\.streamId), [100, 200, 7])
        XCTAssertEqual(fitted.fitPinned(now), fitted)
    }
}
