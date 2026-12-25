import XCTest
@testable import BunnyCore

/// Plays the streams named good; the others fail at once, or load for ever.
@MainActor
final class FakeEngine: PlaybackEngine {
    enum Stream { case plays, fails, hangs, silent }
    var onEvent: ((EngineEvent) -> Void)?
    var streams: [Int: Stream] = [:]
    private(set) var played: [Int] = []
    private(set) var current: Int?
    var clock: Int64 = 0
    var loudness: Double? { current.flatMap { streams[$0] } == .silent ? -90 : -20 }
    var audioTracks: [TrackChoice] = []
    var subtitleTracks: [TrackChoice] = []

    func play(_ url: URL) {
        let id = Int(url.deletingPathExtension().lastPathComponent)!
        played.append(id)
        current = id
        clock = 0
        switch streams[id] ?? .plays {
        case .plays, .silent:
            audioTracks = [TrackChoice(id: 1, label: "Track 1 - [Polish]", selected: true), TrackChoice(id: 2, label: "Track 2 - [English]", selected: false)]
            run(id)
        case .fails:
            Task { if self.current == id { self.onEvent?(.failed) } }
        case .hangs: break
        }
    }

    private func run(_ id: Int) {
        Task {
            while current == id {
                clock += 1
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
    }

    func stop() {
        current = nil
        audioTracks = []
    }
    func selectAudio(_ id: Int) { for i in audioTracks.indices { audioTracks[i].selected = audioTracks[i].id == id } }
    func selectSubtitle(_ id: Int?) {}
}

@MainActor
final class PlayerTests: XCTestCase {
    private var engine: FakeEngine!
    private var player: PlayerModel!
    private var watched: [Int] = []
    private var alternates: [Channel] = []
    private var usage: (active: Int, max: Int)? = (0, 1)

    private func start(_ streams: [Int: FakeEngine.Stream], index: Int = 0, settings: PlaybackSettings = PlaybackSettings(), configure: (PlayerModel) -> Void = { _ in }) {
        engine = FakeEngine()
        engine.streams = streams
        let services = PlayerServices(
            streamURL: { URL(string: "http://tv/live/\($0.streamId).ts") },
            usage: { [unowned self] in usage },
            alternates: { [unowned self] _ in alternates },
            guide: { [EpgEntry(title: "On \($0.name)", description: "", start: 0, end: 1)] },
            watched: { [unowned self] in watched.append($0.streamId) }
        )
        let queue = PlaybackQueue(title: "Test", channels: [Channel(1, "One"), Channel(2, "Two"), Channel(3, "Three")], index: index)
        player = PlayerModel(queue: queue, engine: engine, services: services, settings: settings, autoplaySeconds: 10, second: 0.01)
        configure(player)
        player.start()
    }

    override func tearDown() async throws { await MainActor.run { player?.close() } }

    func testPlaysAndZapsAround() async {
        start([:])
        await eventually("One plays") { self.player.status == .playing }
        XCTAssertEqual(watched, [1])
        await eventually("its guide shows") { self.player.guide.first?.title == "On One" }

        player.previous()
        XCTAssertEqual(player.playing.name, "Three")
        XCTAssertEqual(player.status, .loading)
        await eventually("Three plays") { self.player.status == .playing }
        player.last()
        XCTAssertEqual(player.playing.name, "One")
        player.last()
        XCTAssertEqual(player.playing.name, "Three")
    }

    func testAChannelThatFailsIsTriedAgainThenItsOtherFeedThenTheNextOne() async {
        alternates = [Channel(11, "One FHD")]
        start([1: .fails, 11: .fails])
        await eventually("the next one plays") { self.player.status == .playing }
        XCTAssertEqual(engine.played, [1, 1, 11, 11, 2])
        XCTAssertEqual(player.index, 1)
        XCTAssertEqual(player.notice, "One is off – switched to Two")
        XCTAssertEqual(watched, [2])
    }

    func testAnotherFeedKeepsThePlaceInTheList() async {
        alternates = [Channel(11, "One FHD")]
        start([1: .fails])
        await eventually("the other feed plays") { self.player.status == .playing }
        XCTAssertEqual(player.index, 0)
        XCTAssertEqual(player.playing.name, "One FHD")
        XCTAssertEqual(player.notice, "One is off – playing One FHD")
    }

    func testAStuckChannelIsLeft() async {
        start([1: .hangs])
        await eventually("the next one plays") { self.player.status == .playing }
        XCTAssertEqual(engine.played, [1, 1, 2])
    }

    func testWhenEverythingIsOffItSaysSo() async {
        start([1: .fails, 2: .fails, 3: .fails])
        await eventually("it gives up") { if case .failed = self.player.status { return true } else { return false } }
        XCTAssertEqual(player.status, .failed("Three is not available right now: it couldn't be opened."))
        XCTAssertNil(engine.current)
    }

    func testAFullAccountIsntHuntedThrough() async {
        usage = (1, 1)
        start([1: .fails, 2: .fails, 3: .fails])
        await eventually("it stops") { if case .failed(let m) = self.player.status { return m.contains("in use") } else { return false } }
        XCTAssertEqual(engine.played, [1, 1])

        // Retry, once the other device has stopped.
        engine.streams = [:]
        player.reload()
        await eventually("it plays") { self.player.status == .playing }
    }

    func testOurOwnLastStreamIsWaitedForAfterZapping() async {
        start([2: .fails])
        await eventually("One plays") { self.player.status == .playing }
        // One stream allowed, and the provider still counts the one we've just left.
        usage = (1, 1)
        player.next()
        Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.usage = (0, 1)
            self.engine.streams = [:]
        }
        await eventually("Two plays") { self.player.status == .playing && self.engine.current == 2 }
        XCTAssertEqual(engine.played, [1, 2, 2], "once more when the account is free, and no other channel")
        XCTAssertNil(player.notice)
    }

    func testASilentChannelIsLeftUnlessThatsTurnedOff() async throws {
        start([1: .silent])
        await eventually("Two plays") { self.player.playing.streamId == 2 && self.player.status == .playing }
        player.close()

        var settings = PlaybackSettings()
        settings.skipSilent = false
        start([1: .silent], settings: settings)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(player.playing.streamId, 1)
    }

    func testAllSilentEndsTheHunt() async {
        start([1: .silent, 2: .silent, 3: .silent])
        await eventually("it gives up") { if case .failed(let m) = self.player.status { return m.contains("No channel here has sound") } else { return false } }
    }

    func testInTheBackgroundNothingPlaysAndItComesBackLive() async throws {
        start([:])
        await eventually("it plays") { self.player.status == .playing }
        player.toBackground()
        XCTAssertNil(engine.current)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(engine.played, [1], "nothing retries meanwhile")
        player.toForeground()
        await eventually("it plays again") { self.player.status == .playing }
        XCTAssertEqual(engine.played, [1, 1])
    }

    func testPickedLanguagesAreUsed() async {
        start([:]) { $0.audioLanguage = "English" }
        await eventually("it plays") { self.player.status == .playing }
        XCTAssertEqual(player.audioTracks.first(where: \.selected)?.id, 2)
        player.selectAudio(player.audioTracks[0])
        XCTAssertEqual(player.audioTracks.first(where: \.selected)?.id, 1)
    }

    func testAutoplayGoesThroughTheList() async throws {
        start([:])
        player.toggleAutoplay()
        await eventually("the next channel comes on") { self.player.index == 1 }
        player.toggleAutoplay()
        XCTAssertEqual(player.autoplay?.paused, true)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(player.index, 1)
        player.stopAutoplay()
        XCTAssertNil(player.autoplay)
    }

    func testAutoplayClock() {
        var autoplay: Autoplay? = Autoplay(secondsLeft: 60)
        var seconds = 0
        while let now = autoplay {
            autoplay = now.tick(.playing)
            seconds += 1
        }
        XCTAssertEqual(seconds, 60)
        XCTAssertEqual(Autoplay(secondsLeft: 42).tick(.loading), Autoplay(secondsLeft: 42))
        XCTAssertEqual(Autoplay(secondsLeft: 42, paused: true).tick(.playing), Autoplay(secondsLeft: 42, paused: true))
        XCTAssertEqual(Autoplay(secondsLeft: 60).tick(.failed("off")), Autoplay(secondsLeft: 2))
        XCTAssertNil(Autoplay(secondsLeft: 1).tick(.failed("off")))
    }
}
