import Foundation
import Observation

/// Where the login is kept: the keychain in the app, memory in tests.
@MainActor
public protocol SecretStore {
    func read(_ name: String) -> Data?
    func write(_ name: String, _ value: Data?)
}

@MainActor
public final class MemorySecrets: SecretStore {
    private var values: [String: Data] = [:]
    public init() {}
    public func read(_ name: String) -> Data? { values[name] }
    public func write(_ name: String, _ value: Data?) { values[name] = value }
}

@MainActor
@Observable
public final class SettingsStore {
    public private(set) var credentials: Credentials?
    /// Every setting that is synced, as the Android app writes them (also those only it has).
    private(set) var synced: [String: JSONValue]
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private let defaults: UserDefaults

    /// What a new setup starts with; the Android app needs these to read it.
    static let initial: [String: JSONValue] = [
        "format": .string("TS"), "tryAlternates": .bool(true), "nextInList": .bool(true), "stallTimeoutSec": .int(15),
        "epgEnabled": .bool(true), "epgUrl": .string(""),
    ]

    public init(secrets: SecretStore, defaults: UserDefaults) {
        self.secrets = secrets
        self.defaults = defaults
        credentials = secrets.read("login").flatMap { try? JSONDecoder().decode(Credentials.self, from: $0) }
        let saved = defaults.data(forKey: "synced").flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) }
        synced = Self.initial.merging(saved ?? [:]) { _, saved in saved }
    }

    public func signIn(_ creds: Credentials) {
        credentials = creds
        secrets.write("login", try? JSONEncoder().encode(creds))
        defaults.set(creds.server, forKey: "server")
    }

    /// The server is kept, so signing back in only needs the username and password.
    public func signOut() {
        credentials = nil
        secrets.write("login", nil)
    }

    public var lastServer: String { defaults.string(forKey: "server") ?? "" }

    public var playback: PlaybackSettings {
        get {
            var p = PlaybackSettings()
            p.format = synced["format"]?.string.flatMap(StreamFormat.init) ?? p.format
            p.tryAlternates = synced["tryAlternates"]?.bool ?? p.tryAlternates
            p.nextInList = synced["nextInList"]?.bool ?? p.nextInList
            p.stallTimeoutSec = synced["stallTimeoutSec"]?.int ?? p.stallTimeoutSec
            p.skipSilent = synced["skipSilent"]?.bool ?? p.skipSilent
            return p
        }
        set {
            var values = synced
            values["format"] = .string(newValue.format.rawValue)
            values["tryAlternates"] = .bool(newValue.tryAlternates)
            values["nextInList"] = .bool(newValue.nextInList)
            values["stallTimeoutSec"] = .int(newValue.stallTimeoutSec)
            // On by default and left out then, like the Android app does.
            values["skipSilent"] = newValue.skipSilent ? nil : .bool(false)
            replaceSynced(values)
        }
    }

    func replaceSynced(_ values: [String: JSONValue]) {
        let complete = Self.initial.merging(values) { _, new in new }
        if complete == synced { return }
        synced = complete
        defaults.set(try? JSONEncoder().encode(complete), forKey: "synced")
        onChange?()
    }

    // --- Kept on this device ---

    /// How long autoplay stays on each channel.
    public var autoplaySeconds: Int = 60 {
        didSet { defaults.set(autoplaySeconds, forKey: "autoplaySeconds") }
    }

    /// Languages picked in the player last; subtitles nil = off.
    public var audioLanguage: String? {
        didSet { defaults.set(audioLanguage, forKey: "audioLanguage") }
    }
    public var subtitleLanguage: String? {
        didSet { defaults.set(subtitleLanguage, forKey: "subtitleLanguage") }
    }

    /// Reads what's kept on this device (separate, so that reading doesn't write it back).
    public func loadDeviceSettings() {
        let seconds = defaults.integer(forKey: "autoplaySeconds")
        if seconds > 0 { autoplaySeconds = seconds }
        audioLanguage = defaults.string(forKey: "audioLanguage")
        subtitleLanguage = defaults.string(forKey: "subtitleLanguage")
    }
}
