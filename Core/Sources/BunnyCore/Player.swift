import Foundation
import Observation

/// One sound or subtitle track of the stream on screen.
public struct TrackChoice: Equatable, Identifiable, Sendable {
    public var id: Int
    public var label: String
    public var selected: Bool

    public init(id: Int, label: String, selected: Bool) {
        self.id = id
        self.label = label
        self.selected = selected
    }

    /// The language in a name such as "Track 1 - [Polish]", to find the same on other channels.
    public var language: String? {
        guard let open = label.lastIndex(of: "["), let close = label[open...].firstIndex(of: "]") else { return nil }
        let name = label[label.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}

public enum EngineEvent: Sendable {
    /// The stream ended or broke.
    case ended, failed
    /// Its sound or subtitle tracks changed.
    case tracks
}

/// What plays the stream: VLC in the app, a stand-in in tests.
@MainActor
public protocol PlaybackEngine: AnyObject {
    var onEvent: ((EngineEvent) -> Void)? { get set }
    /// Moves on while the picture plays; stands still while it's loading or stuck.
    var clock: Int64 { get }
    var audioTracks: [TrackChoice] { get }
    var subtitleTracks: [TrackChoice] { get }
    /// How loud it is right now in LUFS; nil when not known.
    var loudness: Double? { get }
    func play(_ url: URL)
    func stop()
    func selectAudio(_ id: Int)
    /// nil turns subtitles off.
    func selectSubtitle(_ id: Int?)
}

/// What to play: a list of channels and where to start.
public struct PlaybackQueue: Equatable, Sendable, Identifiable {
    public let id = UUID()
    public var title: String
    public var channels: [Channel]
    public var index: Int
    public var autoplay: Bool

    public init(title: String, channels: [Channel], index: Int, autoplay: Bool = false) {
        self.title = title
        self.channels = channels
        self.index = index
        self.autoplay = autoplay
    }
}

public enum PlaybackStatus: Equatable, Sendable {
    case loading
    case playing
    case failed(String)
}

/// Autoplay: the next channel comes on when `secondsLeft` runs out (unless paused).
public struct Autoplay: Equatable, Sendable {
    public var secondsLeft: Int
    public var paused = false

    public init(secondsLeft: Int, paused: Bool = false) {
        self.secondsLeft = secondsLeft
        self.paused = paused
    }

    /// One second later, or nil when it's time for the next channel. The clock runs while a
    /// channel is on, not while it's loading; one that failed isn't worth the full wait.
    public func tick(_ status: PlaybackStatus) -> Autoplay? {
        if paused || status == .loading { return self }
        var left = secondsLeft
        if case .failed = status { left = min(left, 3) }
        return left <= 1 ? nil : Autoplay(secondsLeft: left - 1)
    }
}

/// What the player needs from the rest of the app.
@MainActor
public struct PlayerServices {
    public var streamURL: (Channel) -> URL?
    /// Streams in use and allowed on the account.
    public var usage: () async -> (active: Int, max: Int)?
    public var alternates: (Channel) async -> [Channel]
    public var guide: (Channel) async -> [EpgEntry]
    /// The channel really plays (for "Recently watched").
    public var watched: (Channel) -> Void

    public init(
        streamURL: @escaping (Channel) -> URL?,
        usage: @escaping () async -> (active: Int, max: Int)?,
        alternates: @escaping (Channel) async -> [Channel],
        guide: @escaping (Channel) async -> [EpgEntry],
        watched: @escaping (Channel) -> Void
    ) {
        self.streamURL = streamURL
        self.usage = usage
        self.alternates = alternates
        self.guide = guide
        self.watched = watched
    }
}

/// Zapping and failover: a channel that fails is tried once more, then (depending on settings)
/// replaced by another feed of it, then by the next channel in the list being watched.
@MainActor
@Observable
public final class PlayerModel {
    public let title: String
    public let channels: [Channel]
    /// The channel picked in the list.
    public private(set) var index: Int
    /// What's on screen: the channel picked or another feed of it.
    public private(set) var playing: Channel
    public private(set) var status: PlaybackStatus = .loading
    public private(set) var notice: String?
    public private(set) var guide: [EpgEntry] = []
    public private(set) var previousIndex: Int?
    public private(set) var autoplay: Autoplay?
    public private(set) var audioTracks: [TrackChoice] = []
    public private(set) var subtitleTracks: [TrackChoice] = []

    @ObservationIgnored public var settings: PlaybackSettings
    @ObservationIgnored public var autoplaySeconds: Int
    /// Languages picked before, used on every channel that has them.
    @ObservationIgnored public var audioLanguage: String?
    @ObservationIgnored public var subtitleLanguage: String?

    @ObservationIgnored private let engine: PlaybackEngine
    @ObservationIgnored private let services: PlayerServices
    /// Length of a second; shorter in tests.
    @ObservationIgnored private let second: Double

    @ObservationIgnored private var failed = Set<Int>()
    @ObservationIgnored private var retried = Set<Int>()
    @ObservationIgnored private var hops = 0
    /// Channels skipped in a row for being silent; ends the hunt when none in the list has sound.
    @ObservationIgnored private var silentSkips = 0
    @ObservationIgnored private var recovery: Task<Void, Never>?
    @ObservationIgnored private var guideTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var background = false
    @ObservationIgnored private var lastClock: Int64 = 0
    @ObservationIgnored private var still = 0
    @ObservationIgnored private var silentFor = 0
    @ObservationIgnored private var tracksChosen = false
    /// Whether a stream of ours was let go of, and when: the provider counts it for a while longer.
    @ObservationIgnored private var letGo: Date?

    private static let maxHops = 8
    /// How long the provider may take to notice that our last stream is over.
    private static let handoverSeconds = 8.0
    private static let silentSeconds = 5
    /// Quieter than this is silence (speech is around -23).
    private static let silence = -60.0

    public init(
        queue: PlaybackQueue, engine: PlaybackEngine, services: PlayerServices, settings: PlaybackSettings,
        autoplaySeconds: Int = 60, previous: Channel? = nil, second: Double = 1
    ) {
        title = queue.title
        channels = queue.channels
        index = queue.index
        playing = queue.channels[queue.index]
        self.engine = engine
        self.services = services
        self.settings = settings
        self.autoplaySeconds = autoplaySeconds
        self.second = second
        previousIndex = previous.flatMap { p in queue.channels.firstIndex { $0.streamId == p.streamId } }.flatMap { $0 == queue.index ? nil : $0 }
    }

    public func start(autoplay: Bool = false) {
        engine.onEvent = { [weak self] event in self?.handle(event) }
        select(index)
        if autoplay { self.autoplay = Autoplay(secondsLeft: autoplaySeconds) }
        ticker?.cancel()
        ticker = Task { [weak self, second] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(second * 1_000_000_000))
                if Task.isCancelled { return }
                self?.tick()
            }
        }
    }

    /// Lets go of the stream for good.
    public func close() {
        for task in [ticker, recovery, guideTask, noticeTask] { task?.cancel() }
        engine.onEvent = nil
        engine.stop()
    }

    // --- Picking what's on ---

    public func next() { select(index + 1) }
    public func previous() { select(index - 1) }

    /// Back to the channel watched before this one (and again to come back).
    public func last() { if let previousIndex { select(previousIndex) } }

    public func select(_ i: Int) {
        let wrapped = ((i % channels.count) + channels.count) % channels.count
        resetFailover()
        if wrapped != index {
            previousIndex = index
            index = wrapped
        }
        // Every change of channel gets the full autoplay time.
        autoplay?.secondsLeft = autoplaySeconds
        play(channels[wrapped], notice: nil)
    }

    /// Another feed of the channel, picked by hand; the place in the list stays.
    public func playFeed(_ channel: Channel) {
        resetFailover()
        play(channel, notice: nil)
    }

    public func reload() { playFeed(playing) }

    /// Off -> on -> paused -> on.
    public func toggleAutoplay() {
        if let now = autoplay { autoplay?.paused = !now.paused } else { autoplay = Autoplay(secondsLeft: autoplaySeconds) }
    }

    public func stopAutoplay() { autoplay = nil }

    public func selectAudio(_ track: TrackChoice) {
        engine.selectAudio(track.id)
        refreshTracks()
    }

    public func selectSubtitle(_ track: TrackChoice?) {
        engine.selectSubtitle(track?.id)
        refreshTracks()
    }

    // --- The app going away and coming back ---

    /// Stops the stream (sound and connection), keeps the channel.
    public func toBackground() {
        background = true
        if status == .playing { letGo = Date() }
        stopRecovery()
        engine.stop()
    }

    /// The live picture of the same channel again.
    public func toForeground() {
        if !background { return }
        background = false
        if case .failed = status { return }
        reload()
    }

    // --- Inside ---

    private func resetFailover() {
        failed = []
        retried = []
        hops = 0
        silentSkips = 0
    }

    private func play(_ channel: Channel, notice: String?) {
        stopRecovery()
        if status == .playing { letGo = Date() }
        playing = channel
        guide = []
        audioTracks = []
        subtitleTracks = []
        show(notice)
        tune()
        guideTask?.cancel()
        guideTask = Task { [weak self, services] in
            let entries = await services.guide(channel)
            if !Task.isCancelled { self?.guide = entries }
        }
    }

    /// Connects to the stream of `playing`.
    private func tune() {
        status = .loading
        lastClock = 0
        still = 0
        silentFor = 0
        tracksChosen = false
        // In the background only the channel changes; it starts on return.
        if background { return }
        guard let url = services.streamURL(playing) else { return fail("The server address isn't valid.") }
        engine.play(url)
    }

    private func handle(_ event: EngineEvent) {
        if background { return }
        switch event {
        case .ended: onFailure("the stream ended")
        case .failed: onFailure("it couldn't be opened")
        case .tracks: refreshTracks()
        }
    }

    private func tick() {
        if background { return }
        watchPicture()
        if let now = autoplay {
            if let ticked = now.tick(status) { autoplay = ticked } else { next() }
        }
    }

    private func watchPicture() {
        if case .failed = status { return }
        if recovery != nil { return }
        let clock = engine.clock
        if clock > lastClock {
            lastClock = clock
            still = 0
            if status != .playing { onPlaying() }
            watchSound()
            return
        }
        lastClock = clock
        still += 1
        if still >= settings.stallTimeoutSec {
            still = 0
            onFailure("it kept buffering")
        }
    }

    private func onPlaying() {
        status = .playing
        failed = []
        retried = []
        hops = 0
        refreshTracks()
        services.watched(playing)
    }

    /// A channel that's "on" but shows a still "unavailable" screen has no sound: after a few
    /// seconds of that it counts as off.
    private func watchSound() {
        guard settings.skipSilent else { return }
        let silent = engine.audioTracks.isEmpty || (engine.loudness ?? 0) < Self.silence
        silentFor = silent ? silentFor + 1 : 0
        if !silent { silentSkips = 0 }
        if silentFor < Self.silentSeconds { return }
        silentSkips += 1
        if silentSkips > min(channels.count, Self.maxHops) {
            fail("No channel here has sound right now – they all look off.")
        } else {
            recover { await $0.failOver("there's no sound – it looks off") }
        }
    }

    private func onFailure(_ reason: String) {
        if recovery != nil { return }
        if case .failed = status { return }
        if status == .playing { letGo = Date() }
        let channel = playing
        engine.stop()
        status = .loading
        // 1. Once more: servers often drop a connection or two. With one stream allowed on the
        //    account it's also refused while our own last one still counts, a moment after zapping:
        //    then once more as soon as that's over.
        if retried.insert(channel.streamId).inserted {
            recover { model in
                await model.wait(1)
                while model.lastStreamMayCount, !Task.isCancelled, let usage = await model.services.usage(), usage.max > 0, usage.active >= usage.max {
                    await model.wait(1)
                }
                if !Task.isCancelled { model.tune() }
            }
            return
        }
        recover { model in
            // 2. Every stream on the account is taken: someone else is watching. Say so instead of
            //    hopping through channels that would all be refused too.
            if let usage = await model.services.usage(), usage.max > 0, usage.active >= usage.max {
                if Task.isCancelled { return }
                let (streams, are) = usage.max == 1 ? ("stream", "is") : ("streams", "are")
                model.fail(
                    "Stopped: all \(usage.max) \(streams) on your account \(are) in use – someone else is watching. "
                        + "Retry takes it back (their stream will likely stop)."
                )
                return
            }
            if !Task.isCancelled { await model.failOver(reason) }
        }
    }

    private var lastStreamMayCount: Bool {
        letGo.map { Date().timeIntervalSince($0) < Self.handoverSeconds * second } ?? false
    }

    private func stopRecovery() {
        recovery?.cancel()
        recovery = nil
    }

    /// Runs one recovery step; nothing else reacts to the stream meanwhile.
    private func recover(_ step: @escaping @MainActor (PlayerModel) async -> Void) {
        recovery?.cancel()
        recovery = Task { [weak self] in
            guard let self else { return }
            await step(self)
            // Cancelled: by a channel change, or by the step itself moving to another channel.
            if !Task.isCancelled { self.recovery = nil }
        }
    }

    private func failOver(_ reason: String) async {
        failed.insert(playing.streamId)
        let wanted = channels[index]
        hops += 1
        if hops > Self.maxHops { return fail("Nothing played after \(Self.maxHops) attempts. Check your connection.") }

        // 3. Another feed of the channel asked for.
        if settings.tryAlternates {
            let feeds = await services.alternates(wanted)
            if Task.isCancelled { return }
            if let feed = feeds.first(where: { !failed.contains($0.streamId) }) {
                return play(feed, notice: "\(wanted.name) is off – playing \(feed.name)")
            }
        }
        // 4. The next channel in the list.
        if settings.nextInList, channels.count > 1 {
            let order = (1..<channels.count).map { (index + $0) % channels.count }
            if let i = order.first(where: { !failed.contains(channels[$0].streamId) }) {
                index = i
                return play(channels[i], notice: "\(wanted.name) is off – switched to \(channels[i].name)")
            }
        }
        fail("\(wanted.name) is not available right now: \(reason).")
    }

    private func fail(_ message: String) {
        engine.stop()
        status = .failed(message)
    }

    private func refreshTracks() {
        if !tracksChosen, !engine.audioTracks.isEmpty {
            // The languages picked before, once per stream; a pick by hand afterwards stays.
            tracksChosen = true
            if let language = audioLanguage, let track = engine.audioTracks.first(where: { $0.language == language }) {
                engine.selectAudio(track.id)
            }
            let subtitles = subtitleLanguage.flatMap { l in engine.subtitleTracks.first { $0.language == l } }
            engine.selectSubtitle(subtitles?.id)
        }
        audioTracks = engine.audioTracks
        subtitleTracks = engine.subtitleTracks
    }

    private func show(_ text: String?) {
        noticeTask?.cancel()
        notice = text
        if text == nil { return }
        noticeTask = Task { [weak self] in
            await self?.wait(6)
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    private func wait(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * second * 1_000_000_000))
    }
}
