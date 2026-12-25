import BunnyCore
import ImageIO
import SwiftUI

extension Color {
    static let accent = Color("AccentColor")
    static let background = Color("Background")
    static let card = Color(red: 0x17 / 255, green: 0x1D / 255, blue: 0x23 / 255)
    static let logoBack = Color(red: 0x1E / 255, green: 0x25 / 255, blue: 0x2C / 255)
}

/// Channel logos, scaled down and kept in memory; each address is fetched once.
@MainActor
final class LogoLoader {
    static let shared = LogoLoader()
    private let cache = NSCache<NSString, UIImage>()
    private var running: [String: Task<UIImage?, Never>] = [:]
    private var missing = Set<String>()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 100 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    func cached(_ address: String) -> UIImage? { cache.object(forKey: address as NSString) }

    func load(_ address: String) async -> UIImage? {
        if let image = cached(address) { return image }
        if missing.contains(address) { return nil }
        if let task = running[address] { return await task.value }
        let task = Task.detached { [session] () -> UIImage? in
            guard let url = URL(string: address), let (data, _) = try? await session.data(from: url) else { return nil }
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 160, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
            return CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options) }.map { UIImage(cgImage: $0) }
        }
        running[address] = task
        let image = await task.value
        running[address] = nil
        if let image { cache.setObject(image, forKey: address as NSString) } else { missing.insert(address) }
        return image
    }
}

struct ChannelLogo: View {
    let address: String?
    var size: CGFloat = 44
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.2).fill(Color.logoBack)
            if let image = image ?? address.flatMap(LogoLoader.shared.cached) {
                Image(uiImage: image).resizable().scaledToFit().padding(size * 0.1)
            } else {
                Image(systemName: "tv").foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: address) {
            image = nil
            if let address { image = await LogoLoader.shared.load(address) }
        }
    }
}

/// One channel: tap to watch, star or long-press for favorites.
struct ChannelRow: View {
    @Environment(AppModel.self) private var app
    let channel: Channel
    var subtitle: String?
    let onPlay: () -> Void

    var body: some View {
        let favorite = app.library.library.isFavorite(channel.streamId)
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    ChannelLogo(address: channel.icon)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.name).lineLimit(2).multilineTextAlignment(.leading)
                        if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { app.library.toggleFavorite(channel) } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .foregroundStyle(favorite ? Color.accent : .secondary)
                    .frame(width: 36, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(favorite ? "Remove \(channel.name) from favorites" : "Add \(channel.name) to favorites")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .background(Color.card, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Channels in as many columns as fit.
struct ChannelGrid: View {
    let channels: [Channel]
    var subtitle: (Channel) -> String? = { _ in nil }
    let onPlay: (Int) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 10)], spacing: 10) {
            ForEach(Array(channels.enumerated()), id: \.element.streamId) { index, channel in
                ChannelRow(channel: channel, subtitle: subtitle(channel)) { onPlay(index) }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}

/// The channel list once it's there; loading and errors until then.
struct WithCatalog<Content: View>: View {
    @Environment(AppModel.self) private var app
    @ViewBuilder let content: (Catalog) -> Content

    var body: some View {
        if let catalog = app.browsable {
            content(catalog)
        } else if case .failed(let message) = app.catalog.state {
            ContentUnavailableView {
                Label("Couldn't load channels", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") { Task { await app.loadCatalog(force: true) } }.buttonStyle(.borderedProminent)
            }
        } else {
            ProgressView("Loading channels…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.headline).foregroundStyle(Color.accent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
            .accessibilityAddTraits(.isHeader)
    }
}
