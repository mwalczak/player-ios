import BunnyCore
import SwiftUI

/// Full-screen player: tap for the controls, swipe left or right for the next or previous channel.
struct PlayerScreen: View {
    @Environment(\.scenePhase) private var phase
    let app: AppModel
    let queue: PlaybackQueue
    @State private var player: PlayerModel
    /// Every stream on the account was in use when opening this: ask before cutting someone off.
    @State private var busy: (active: Int, max: Int)?
    @State private var controls = true
    /// Counts what's done with the controls; they hide a while after the last one.
    @State private var touched = 0
    @State private var sheet: PlayerSheet?
    @State private var aspect = VLCEngine.Aspect.fit

    init(queue: PlaybackQueue, creds: Credentials, app: AppModel) {
        self.app = app
        self.queue = queue
        let model = PlayerModel(
            queue: queue, engine: app.vlc, services: app.playerServices(creds), settings: app.settings.playback,
            autoplaySeconds: app.settings.autoplaySeconds,
            previous: app.library.library.recent.first { $0.streamId != queue.channels[queue.index].streamId }
        )
        model.audioLanguage = app.settings.audioLanguage
        model.subtitleLanguage = app.settings.subtitleLanguage
        _player = State(initialValue: model)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VLCSurface(engine: app.vlc).ignoresSafeArea()
                .accessibilityElement()
                .accessibilityIdentifier("picture")
                .accessibilityValue(state)
            // Over the picture, so taps and swipes land here and not in VLC's view.
            Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { controls.toggle() } ; touched += 1 }
                .gesture(DragGesture(minimumDistance: 50).onEnded { drag in
                    let (x, y) = (drag.translation.width, drag.translation.height)
                    if abs(x) > abs(y) * 1.5 { x < 0 ? player.next() : player.previous() } else if y > 120 { close() }
                })
                .accessibilityHidden(true)
            center
            if controls {
                PlayerControls(player: player, app: app, aspect: $aspect, sheet: $sheet, touched: $touched, close: close).transition(.opacity)
            }
            if let notice = player.notice {
                Text(notice).padding(.horizontal, 16).padding(.vertical, 10).background(.ultraThinMaterial, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 70)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task { await open() }
        .task(id: touched) {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled && sheet == nil && player.status == .playing { withAnimation { controls = false } }
        }
        .onChange(of: player.status) { _, _ in touched += 1 }
        .onChange(of: aspect) { _, aspect in app.vlc.aspect = aspect }
        .onChange(of: app.settings.playback) { _, playback in player.settings = playback }
        .onChange(of: phase) { _, phase in
            // Another app in front: no sound from here, and the stream is free for other devices.
            if phase == .background { player.toBackground() } else if phase == .active { player.toForeground() }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            AppDelegate.allow(.landscape)
        }
        .onDisappear {
            player.close()
            app.playerClosed = Date()
            UIApplication.shared.isIdleTimerDisabled = false
            AppDelegate.allow(.allButUpsideDown)
        }
        .sheet(item: $sheet, onDismiss: { touched += 1 }) { sheet in
            NavigationStack {
                PlayerSheetView(sheet: sheet, player: player, catalog: app.catalog.catalog) { self.sheet = nil }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("All streams are in use", isPresented: Binding(get: { busy != nil }, set: { if !$0 { busy = nil } }), presenting: busy) { _ in
            Button("Watch anyway") { player.start(autoplay: queue.autoplay) }
            Button("Cancel", role: .cancel) { close() }
        } message: { usage in
            Text("Your account allows \(usage.max) at a time and \(usage.active) \(usage.active == 1 ? "is" : "are") in use right now – probably someone else is watching. If you start, their stream will most likely stop.")
        }
    }

    @ViewBuilder private var center: some View {
        switch player.status {
        case .loading: ProgressView().controlSize(.large).tint(.white)
        case .playing: EmptyView()
        case .failed(let message):
            VStack(spacing: 16) {
                Text(message).multilineTextAlignment(.center)
                HStack {
                    Button("Retry") { player.select(player.index) }.buttonStyle(.borderedProminent).foregroundStyle(.black)
                    Button("Next channel") { player.next() }.buttonStyle(.bordered)
                }
            }
            .padding(24)
            .frame(maxWidth: 460)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var state: String {
        switch player.status {
        case .loading: "loading"
        case .playing: "playing \(player.playing.name)"
        case .failed(let message): "failed: \(message)"
        }
    }

    private func open() async {
        // The provider still counts our own stream for a moment after it's closed.
        let ours = Date().timeIntervalSince(app.playerClosed) < 15
        if !ours, let usage = await app.usage(), usage.max > 0, usage.active >= usage.max { busy = usage } else { player.start(autoplay: queue.autoplay) }
    }

    private func close() { app.queue = nil }
}

private struct VLCSurface: UIViewRepresentable {
    let engine: VLCEngine
    func makeUIView(context: Context) -> UIView { engine.surface }
    func updateUIView(_ view: UIView, context: Context) {}
}

enum PlayerSheet: String, Identifiable {
    case channels, feeds, guide
    var id: String { rawValue }
}

private struct PlayerControls: View {
    let player: PlayerModel
    let app: AppModel
    @Binding var aspect: VLCEngine.Aspect
    @Binding var sheet: PlayerSheet?
    @Binding var touched: Int
    let close: () -> Void

    var body: some View {
        VStack {
            HStack(spacing: 4) {
                button("Close", "xmark", action: close)
                ChannelLogo(address: player.playing.icon, size: 40)
                VStack(alignment: .leading) {
                    Text(player.playing.name).font(.headline).lineLimit(1)
                    Text("\(player.index + 1) / \(player.channels.count) · \(player.title)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.leading, 6)
                Spacer(minLength: 8)
                let favorite = app.library.library.isFavorite(player.playing.streamId)
                button(favorite ? "Remove from favorites" : "Add to favorites", favorite ? "star.fill" : "star", on: favorite) { app.library.toggleFavorite(player.playing) }
                // Only when the stream offers a choice.
                if player.audioTracks.count > 1 { sound }
                if !player.subtitleTracks.isEmpty { subtitles }
                Menu {
                    Picker("Picture", selection: $aspect) { ForEach(VLCEngine.Aspect.allCases, id: \.self) { Text($0.rawValue) } }
                } label: { icon("aspectratio") }.accessibilityLabel("Picture size")
                button("Other feeds of this channel", "arrow.triangle.branch") { sheet = .feeds }
                button("Channel list", "list.bullet") { sheet = .channels }
            }
            .padding(12)
            .background(LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            Spacer()
            VStack(alignment: .leading, spacing: 10) {
                if let now = player.guide.first {
                    Button { sheet = .guide } label: { NowPlaying(now: now, next: player.guide.dropFirst().first) }.buttonStyle(.plain)
                }
                HStack(spacing: 20) {
                    let several = player.channels.count > 1
                    button("Previous channel", "backward.end.fill", size: 28, enabled: several) { player.previous() }
                    button("Next channel", "forward.end.fill", size: 28, enabled: several) { player.next() }
                    button("Last channel", "arrow.uturn.backward", enabled: player.previousIndex != nil) { player.last() }
                    button("Reload", "arrow.clockwise") { player.reload() }
                    let autoplay = player.autoplay
                    button(autoplay == nil ? "Start autoplay" : autoplay!.paused ? "Resume autoplay" : "Pause autoplay",
                           autoplay == nil ? "arrow.triangle.2.circlepath" : autoplay!.paused ? "play.fill" : "pause.fill", on: autoplay != nil, enabled: several) { player.toggleAutoplay() }
                    if let autoplay {
                        Text(autoplay.paused ? "paused" : "next in \(autoplay.secondsLeft) s").font(.caption).monospacedDigit()
                        button("Turn autoplay off", "xmark.circle") { player.stopAutoplay() }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(16)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        }
        .foregroundStyle(.white)
    }

    private var sound: some View {
        Menu {
            ForEach(player.audioTracks) { track in
                Button { player.selectAudio(track); app.settings.audioLanguage = track.language; touched += 1 } label: { choice(track.label, track.selected) }
            }
        } label: { icon("waveform") }.accessibilityLabel("Sound: \(player.audioTracks.count) tracks")
    }

    private var subtitles: some View {
        let on = player.subtitleTracks.contains(where: \.selected)
        return Menu {
            Button { player.selectSubtitle(nil); app.settings.subtitleLanguage = nil; touched += 1 } label: { choice("Off", !on) }
            ForEach(player.subtitleTracks) { track in
                Button { player.selectSubtitle(track); app.settings.subtitleLanguage = track.language; touched += 1 } label: { choice(track.label, track.selected) }
            }
        } label: { icon(on ? "captions.bubble.fill" : "captions.bubble") }.accessibilityLabel(on ? "Subtitles on" : "Subtitles off")
    }

    @ViewBuilder private func choice(_ text: String, _ selected: Bool) -> some View {
        if selected { Label(text, systemImage: "checkmark") } else { Text(text) }
    }

    private func icon(_ name: String, size: CGFloat = 20) -> some View {
        Image(systemName: name).font(.system(size: size)).frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func button(_ label: String, _ name: String, size: CGFloat = 20, on: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button { action(); touched += 1 } label: { icon(name, size: size).foregroundStyle(on ? Color.accentColor : .white) }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.35)
            .accessibilityLabel(label)
    }
}

private struct NowPlaying: View {
    let now: EpgEntry
    let next: EpgEntry?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let time = context.date.timeIntervalSince1970
            VStack(alignment: .leading, spacing: 4) {
                Text(now.title).font(.headline).lineLimit(1)
                ProgressView(value: min(max(time - Double(now.start), 0), Double(max(now.end - now.start, 1))), total: Double(max(now.end - now.start, 1)))
                HStack {
                    Text("\(hour(now.start)) – \(hour(now.end))")
                    Spacer()
                    if let next { Text("Next: \(hour(next.start)) \(next.title)").lineLimit(1) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
    }
}

private func hour(_ seconds: Int64) -> String {
    Date(timeIntervalSince1970: Double(seconds)).formatted(date: .omitted, time: .shortened)
}

/// Channels of the list being watched, other feeds, or what's on later.
private struct PlayerSheetView: View {
    let sheet: PlayerSheet
    let player: PlayerModel
    let catalog: Catalog?
    let done: () -> Void
    @State private var same: [Channel] = []
    @State private var similar: [Channel] = []
    @State private var searched = false

    var body: some View {
        Group {
            switch sheet {
            case .channels:
                ScrollViewReader { scroll in
                    List(Array(player.channels.enumerated()), id: \.element.streamId) { i, channel in
                        row(channel, on: i == player.index) { player.select(i) }
                    }
                    .onAppear { scroll.scrollTo(player.channels[player.index].streamId, anchor: .center) }
                }
            case .feeds:
                List {
                    if !same.isEmpty { Section("Same channel") { ForEach(same) { feed($0) } } }
                    if !similar.isEmpty { Section("Similar names") { ForEach(similar) { feed($0) } } }
                }
                .overlay {
                    if !searched { ProgressView() } else if same.isEmpty && similar.isEmpty { ContentUnavailableView("No other feeds of this channel", systemImage: "arrow.triangle.branch") }
                }
                .task {
                    let channel = player.channels[player.index]
                    if let catalog { (same, similar) = await Task.detached { (catalog.alternates(for: channel), catalog.similar(to: channel)) }.value }
                    // The one the list has, too: to go back to it after trying another.
                    if channel.streamId != player.playing.streamId { same.insert(channel, at: 0) }
                    searched = true
                }
            case .guide:
                List(player.guide, id: \.start) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(hour(entry.start)) – \(hour(entry.end))").font(.caption).foregroundStyle(.secondary)
                        Text(entry.title).bold()
                        if !entry.description.isEmpty { Text(entry.description).font(.callout).foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .navigationTitle(sheet == .channels ? player.title : sheet == .feeds ? "Other feeds" : player.playing.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Done", action: done) }
    }

    private func feed(_ channel: Channel) -> some View {
        row(channel, on: channel.streamId == player.playing.streamId, subtitle: catalog?.category(of: channel)?.name) { player.playFeed(channel) }
    }

    private func row(_ channel: Channel, on: Bool, subtitle: String? = nil, pick: @escaping () -> Void) -> some View {
        Button { pick(); done() } label: {
            HStack(spacing: 12) {
                ChannelLogo(address: channel.icon, size: 36)
                VStack(alignment: .leading) {
                    Text(channel.name).foregroundStyle(on ? Color.accentColor : .primary)
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}
