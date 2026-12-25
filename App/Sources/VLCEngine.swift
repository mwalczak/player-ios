import BunnyCore
import MobileVLCKit
import UIKit

/// Plays streams with VLC, which takes what Apple's player doesn't: raw MPEG-TS and the MP2 sound
/// of Polish (and other European) TV.
///
/// Every stream gets a player of its own: the one before is stopped first, on a queue of its own,
/// because stopping waits for the network and the account may allow a single stream at a time.
@MainActor
final class VLCEngine: NSObject, PlaybackEngine {
    /// How the picture fills the screen.
    enum Aspect: String, CaseIterable { case fit = "Fit", fill = "Fill", stretch = "Stretch" }

    var onEvent: ((EngineEvent) -> Void)?
    let surface = Surface()
    var aspect: Aspect = .fit { didSet { applyAspect() } }

    private var player: VLCMediaPlayer?
    private var screen: UIView?
    private let queue = DispatchQueue(label: "vlc")

    override init() {
        super.init()
        surface.onResize = { [weak self] in self?.applyAspect() }
    }

    func play(_ url: URL) {
        stop()
        let media = VLCMedia(url: url)
        media.addOption(":http-user-agent=\(userAgent)")
        media.addOption(":network-caching=1500")
        let screen = UIView(frame: surface.bounds)
        screen.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.addSubview(screen)
        let player = VLCMediaPlayer()
        player.drawable = screen
        player.delegate = self
        player.media = media
        self.player = player
        self.screen = screen
        applyAspect()
        let box = Unchecked(player)
        queue.async { box.value.play() }
    }

    func stop() {
        guard let old = player else { return }
        old.delegate = nil
        let (box, view) = (Unchecked(old), screen)
        player = nil
        screen = nil
        view?.isHidden = true
        queue.async {
            box.value.stop()
            DispatchQueue.main.async {
                box.value.drawable = nil
                view?.removeFromSuperview()
            }
        }
    }

    var clock: Int64 { Int64(player?.time.intValue ?? 0) }

    /// Loudness of the last 0.4 s; VLC says 0 when it has none yet.
    var loudness: Double? {
        guard let value = player?.momentaryLoudness?.loudnessValue, value != 0 else { return nil }
        return value
    }

    var audioTracks: [TrackChoice] {
        guard let player else { return [] }
        return tracks(player.audioTrackIndexes, player.audioTrackNames, player.currentAudioTrackIndex)
    }

    var subtitleTracks: [TrackChoice] {
        guard let player else { return [] }
        return tracks(player.videoSubTitlesIndexes, player.videoSubTitlesNames, player.currentVideoSubTitleIndex)
    }

    func selectAudio(_ id: Int) { player?.currentAudioTrackIndex = Int32(id) }

    func selectSubtitle(_ id: Int?) { player?.currentVideoSubTitleIndex = Int32(id ?? -1) }

    /// VLC lists "Disable" as track -1.
    private func tracks(_ ids: [Any], _ names: [Any], _ current: Int32) -> [TrackChoice] {
        zip(ids, names).compactMap { id, name in
            guard let id = (id as? NSNumber)?.intValue, id >= 0 else { return nil }
            return TrackChoice(id: id, label: "\(name)", selected: id == Int(current))
        }
    }

    private func applyAspect() {
        guard let player else { return }
        let size = surface.bounds.size
        let ratio = "\(Int(size.width)):\(Int(size.height))"
        let known = size.width > 0 && size.height > 0
        Self.with(aspect == .stretch && known ? ratio : nil) { player.videoAspectRatio = $0 }
        Self.with(aspect == .fill && known ? ratio : nil) { player.videoCropGeometry = $0 }
    }

    private static func with(_ text: String?, _ set: (UnsafeMutablePointer<CChar>?) -> Void) {
        let copy = text.map { strdup($0)! }
        set(copy)
        free(copy)
    }

    /// Where the picture goes.
    final class Surface: UIView {
        var onResize: (() -> Void)?
        private var last = CGSize.zero
        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != last {
                last = bounds.size
                onResize?()
            }
        }
    }

    /// VLC's players take calls from any thread.
    private struct Unchecked<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }
}

extension VLCEngine: VLCMediaPlayerDelegate {
    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        guard let sender = notification.object as? VLCMediaPlayer else { return }
        let (state, id) = (sender.state, ObjectIdentifier(sender))
        DispatchQueue.main.async {
            // Not from a stream that was left meanwhile.
            guard let player = self.player, ObjectIdentifier(player) == id else { return }
            switch state {
            case .error: self.onEvent?(.failed)
            case .ended: self.onEvent?(.ended)
            case .esAdded: self.onEvent?(.tracks)
            default: break
            }
        }
    }
}
