import XCTest
@testable import BunnyCore

/// The same cases as in the Android app's tests, so both read a provider the same way.
final class CatalogTests: XCTestCase {
    func testServerAddressIsNormalizedFromWhateverIsPasted() {
        XCTAssertEqual(ServerUrls.normalizeServer("host.tv:8080"), "http://host.tv:8080")
        XCTAssertEqual(ServerUrls.normalizeServer(" http://host.tv:8080/ "), "http://host.tv:8080")
        XCTAssertEqual(ServerUrls.normalizeServer("https://host.tv/player_api.php?username=a"), "https://host.tv")
        XCTAssertEqual(ServerUrls.normalizeServer("http://host.tv/panel/get.php?username=a&password=b"), "http://host.tv/panel")
        XCTAssertEqual(ServerUrls.normalizeServer("  "), "")
    }

    func testLoginIsReadFromAnM3ULink() {
        let creds = ServerUrls.parseM3uLink("http://host.tv:80/get.php?username=john&password=p%40ss&type=m3u_plus&output=ts")
        XCTAssertEqual(creds, Credentials(server: "http://host.tv:80", username: "john", password: "p@ss"))
        XCTAssertNil(ServerUrls.parseM3uLink("http://host.tv/playlist.m3u"))
    }

    func testStreamURLs() {
        let creds = Credentials(server: "http://host.tv:8080", username: "john", password: "se/c ret&")
        XCTAssertEqual(ServerUrls.liveStream(creds, 42, .ts)?.absoluteString, "http://host.tv:8080/live/john/se%2Fc%20ret%26/42.ts")
        XCTAssertEqual(ServerUrls.liveStream(creds, 42, .hls)?.absoluteString, "http://host.tv:8080/live/john/se%2Fc%20ret%26/42.m3u8")
        XCTAssertEqual(
            ServerUrls.playerApi(creds, action: "x", extra: [("a", "b c")])?.absoluteString,
            "http://host.tv:8080/player_api.php?username=john&password=se%2Fc%20ret%26&action=x&a=b%20c"
        )
    }

    func testAccountTakesStringsAndNumbers() throws {
        let info = try XtreamParser.parseAccount(Data(
            #"{"user_info":{"auth":1,"status":"Active","exp_date":"1767225600","max_connections":"2","active_cons":0,"is_trial":"0"},"server_info":{}}"#.utf8
        ))
        XCTAssertEqual(info, AccountInfo(status: "Active", expiresAt: 1_767_225_600, maxConnections: 2, activeConnections: 0, isTrial: false))
    }

    func testBadLoginsAndExpiredAccountsAreReported() {
        for body in [#"{"user_info":{"auth":0}}"#, #"{"user_info":{"auth":1,"status":"Expired"}}"#, "<html>nginx</html>"] {
            XCTAssertThrowsError(try XtreamParser.parseAccount(Data(body.utf8)), body)
        }
    }

    func testStreamsTolerateMixedTypesAndNulls() {
        let channels = XtreamParser.parseLiveStreams(Data("""
        [
          {"num":1,"name":"US: CNN HD","stream_id":"101","stream_icon":"http://logo/cnn.png","category_id":"5","epg_channel_id":"cnn.us"},
          {"num":"2","name":" BBC One ","stream_id":102,"stream_icon":"","category_id":5,"epg_channel_id":null},
          {"name":"broken entry"}
        ]
        """.utf8))
        XCTAssertEqual(channels, [
            Channel(101, "US: CNN HD", icon: "http://logo/cnn.png", categoryId: "5", epgChannelId: "cnn.us", num: 1),
            Channel(102, "BBC One", categoryId: "5", num: 2),
        ])
    }

    func testShortGuideIsDecoded() {
        func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
        let body = #"{"epg_listings":[{"title":"\#(b64("Wiadomości"))","description":"\#(b64("Skrót"))","start_timestamp":"100","stop_timestamp":200}]}"#
        XCTAssertEqual(XtreamParser.parseShortEpg(Data(body.utf8)), [EpgEntry(title: "Wiadomości", description: "Skrót", start: 100, end: 200)])
    }

    func testNamesOfTheSameChannelReduceToOne() {
        for name in ["US: ESPN HD", "US| ESPN FHD", "ESPN ᴴᴰ (Backup)", "[US] ESPN 1080p", "ESPN"] {
            XCTAssertEqual(ChannelMatcher.baseName(name), "espn", name)
        }
        XCTAssertEqual(ChannelMatcher.baseName("UK: Sky Sports Main Event HD"), "sky sports main event")
        XCTAssertEqual(ChannelMatcher.baseName("HD"), "hd")
        XCTAssertEqual(ChannelMatcher.searchKey("Télé Cinco"), "tele cinco")
        XCTAssertEqual(ChannelMatcher.searchKey("Fabuła ŻÓŁĆ"), "fabula zolc")
    }

    func testOtherFeedsAndSimilarChannels() {
        let espn = Channel(1, "US: ESPN HD", categoryId: "sports")
        let feeds = catalog([], [
            espn, Channel(2, "ESPN FHD", categoryId: "backup"), Channel(3, "US: ESPN SD", categoryId: "sports"), Channel(4, "ESPN 2 HD", categoryId: "sports"),
        ])
        XCTAssertEqual(feeds.alternates(for: espn).map(\.streamId), [3, 2])

        let f1 = Channel(1, "UK: Sky Sports F1 FHD")
        let sky = catalog([], [f1, Channel(2, "Sky Sports F1 HD"), Channel(3, "UK: Sky Sports F1 Extra"), Channel(4, "UK: Sky Sports Main Event"), Channel(5, "US: F1 TV")])
        XCTAssertEqual(sky.alternates(for: f1).map(\.streamId), [2])
        XCTAssertEqual(sky.similar(to: f1).map(\.streamId), [3])
    }

    func testSearchMatchesAllWordsInAnyOrder() {
        let c = catalog([], [Channel(1, "UK: BBC One HD"), Channel(2, "UK: BBC Two"), Channel(3, "One Sports"), Channel(4, "Fabuła")])
        XCTAssertEqual(c.search("one bbc").map(\.streamId), [1])
        XCTAssertEqual(c.search("ONE").map(\.streamId), [1, 3])
        XCTAssertEqual(c.search("fabula").map(\.streamId), [4])
        XCTAssertEqual(c.search("  "), [])
    }

    func testAStreamInTwoCategoriesIsListedOnceOverallAndInBoth() {
        let c = catalog(["1", "128", "3"], [Channel(7, "US: FOX News", categoryId: "1"), Channel(7, "US: FOX News", categoryId: "128"), Channel(8, "US: CNN", categoryId: "128")])
        XCTAssertEqual(c.channels.map(\.streamId), [7, 8])
        XCTAssertEqual(c.channels(in: "1").map(\.streamId), [7])
        XCTAssertEqual(c.channels(in: "128").map(\.streamId), [7, 8])
        XCTAssertEqual(c.emptyCategories.map(\.id), ["3"])
    }

    func testHiddenCategoriesAreLeftOutButSharedChannelsStay() {
        let c = Catalog(
            categories: [Category(id: "1", name: "Poland"), Category(id: "2", name: "XXX"), Category(id: "3", name: "Sports")],
            allRows: [Channel(1, "TVN", categoryId: "1"), Channel(2, "Adult", categoryId: "2"), Channel(3, "Eurosport", categoryId: "2"), Channel(3, "Eurosport", categoryId: "3")],
            loadedAt: Date()
        )
        let visible = c.without(hidden: ["XXX", "Not a category"])
        XCTAssertEqual(visible.categories.map(\.name), ["Poland", "Sports"])
        XCTAssertEqual(visible.channels.map(\.streamId), [1, 3])
        XCTAssertTrue(c.without(hidden: []) === c)
    }

    @MainActor
    func testACappedChannelListIsCompletedAndCached() async throws {
        let http = FakeHTTP { request in
            let url = request.url!.absoluteString
            if url.contains("get_live_categories") { return (#"[{"category_id":"1","category_name":"PL"},{"category_id":"2","category_name":"UK"}]"#, 200) }
            if url.contains("category_id=2") { return (#"[{"stream_id":2,"name":"BBC","category_id":"2"}]"#, 200) }
            return (#"[{"stream_id":1,"name":"TVN","category_id":"1"}]"#, 200)
        }
        let dir = temporaryDirectory()
        let creds = Credentials(server: "http://h", username: "u", password: "p")
        let first = CatalogRepository(client: XtreamClient(http), directory: dir)
        await first.load(creds)
        XCTAssertEqual(first.catalog?.channels.map(\.name), ["TVN", "BBC"])

        // The next start needs no network.
        let offline = CatalogRepository(client: XtreamClient(FakeHTTP { _ in ("", 500) }), directory: dir)
        await offline.load(creds)
        XCTAssertEqual(offline.catalog?.channels.map(\.name), ["TVN", "BBC"])
        // A failed refresh keeps what's there.
        await offline.load(creds, force: true)
        XCTAssertEqual(offline.catalog?.channels.count, 2)

        let empty = CatalogRepository(client: XtreamClient(FakeHTTP { _ in ("", 500) }), directory: temporaryDirectory())
        await empty.load(creds)
        XCTAssertEqual(empty.state, .failed("Server error: HTTP 500"))
    }

    func testSearchingAWholeProviderIsQuick() {
        let rows = (0..<30_000).map { Channel($0, "PL: Kanał Sportowy \($0) ᴴᴰ", categoryId: "\($0 % 300)") }
        let c = catalog([], rows)
        let start = Date()
        XCTAssertEqual(c.search("sportowy 29999 kanal").map(\.streamId), [29_999])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    private func catalog(_ ids: [String], _ rows: [Channel]) -> Catalog {
        Catalog(categories: ids.map { Category(id: $0, name: "Category \($0)") }, allRows: rows, loadedAt: Date())
    }
}
