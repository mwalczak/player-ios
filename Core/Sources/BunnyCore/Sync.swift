import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The key that finds this person's saved setup on the sync server: worked out from the login on
/// the device (exactly as the Android app does), so the server never sees the login itself.
public enum SyncKey {
    public static func forLogin(_ creds: Credentials) -> String {
        let user = creds.username.trimmingCharacters(in: .whitespacesAndNewlines)
        // The host only: the same provider may be typed with or without http://, a port or a path.
        let login = "\(ServerUrls.host(creds.server))\n\(user)\n\(creds.password)"
        return hex(pbkdf2(Data(login.utf8), salt: Data("bunny-player-sync-v1".utf8), iterations: 50_000))
    }

    /// PBKDF2-HMAC-SHA256, one 32-byte block.
    static func pbkdf2(_ password: Data, salt: Data, iterations: Int) -> Data {
        let key = SymmetricKey(data: password)
        var u = Data(HMAC<SHA256>.authenticationCode(for: salt + Data([0, 0, 0, 1]), using: key))
        var result = [UInt8](u)
        for _ in 1..<max(iterations, 1) {
            u = Data(HMAC<SHA256>.authenticationCode(for: u, using: key))
            for (i, byte) in u.enumerated() { result[i] ^= byte }
        }
        return Data(result)
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

/// A share code as people read it: "ABCD-EFGH".
public func formatShareCode(_ code: String) -> String {
    code.count == 8 ? "\(code.prefix(4))-\(code.dropFirst(4))" : code
}

/// What is saved online: the library, and settings (kept whole, also those this app has no use for).
struct SyncPayload: Equatable, Codable, Sendable {
    var library: Library
    var settings: [String: JSONValue]

    init(library: Library, settings: [String: JSONValue]) {
        self.library = library
        self.settings = settings
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        library = try c.decodeIfPresent(Library.self, forKey: AnyKey("library")) ?? Library()
        settings = try c.others(than: ["library"])
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in settings { try c.encode(value, forKey: AnyKey(key)) }
        try c.encode(library, forKey: AnyKey("library"))
    }

    /// Tells whether it changed since it was last saved.
    var fingerprint: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return ((try? encoder.encode(self)).map { SyncKey.hex(SyncKey.sha256($0)) }) ?? ""
    }
}

struct SyncProfile: Codable, Sendable {
    var code: String
    var revision: Int
    var data: SyncPayload
}

struct SyncClient: Sendable {
    enum Fetched: Sendable { case found(SyncProfile), unchanged, notFound }
    enum Saved: Sendable { case ok(code: String, revision: Int), conflict(SyncProfile) }

    let http: HTTPSending
    let baseURL: URL
    /// Names this device in the setup's history.
    let device: String

    func mine(_ key: String, since: Int?) async throws -> Fetched {
        var request = request(key)
        if let since { request.url = URL(string: "\(baseURL.absoluteString)/v1/me?since=\(since)") }
        let (data, status) = try await http.send(request)
        switch status {
        case 200: return .found(try JSONDecoder().decode(SyncProfile.self, from: data))
        case 304: return .unchanged
        case 404: return .notFound
        default: throw AppError("Sync server: HTTP \(status)")
        }
    }

    /// Saves on top of [base] (nil when there is nothing yet).
    func save(_ key: String, base: Int?, _ payload: SyncPayload) async throws -> Saved {
        struct Body: Encodable { let baseRevision: Int?; let data: SyncPayload }
        struct Answer: Decodable { let code: String; let revision: Int }
        var request = request(key)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Headers take plain ASCII only.
        request.setValue(String(String.UnicodeScalarView(device.unicodeScalars.filter { (32...126).contains($0.value) })), forHTTPHeaderField: "X-Device")
        request.httpBody = try JSONEncoder().encode(Body(baseRevision: base, data: payload))
        let (data, status) = try await http.send(request)
        switch status {
        case 200:
            let answer = try JSONDecoder().decode(Answer.self, from: data)
            return .ok(code: answer.code, revision: answer.revision)
        case 409: return .conflict(try JSONDecoder().decode(SyncProfile.self, from: data))
        default: throw AppError("Sync server: HTTP \(status)")
        }
    }

    private func request(_ key: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/me"), cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }
}

/// Keeps favorites, lists, pins and settings on the sync server, shared by every device with the
/// same login (Android ones too). Nothing is uploaded before what's saved has been fetched, so a
/// fresh install never replaces the saved setup with an empty one.
@MainActor
@Observable
public final class SyncManager {
    public private(set) var busy = false
    public private(set) var error: String?
    public private(set) var lastSynced: Date?
    /// This person's share code, once their setup is saved.
    public private(set) var code: String?

    @ObservationIgnored private let client: SyncClient
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let defaults: UserDefaults
    /// True once the saved setup for this login has been fetched (by this run of the app).
    @ObservationIgnored private var linked = false
    @ObservationIgnored private var key: (creds: Credentials, value: String)?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var upload: Task<Void, Never>?
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Wait after the last change before it's uploaded.
    @ObservationIgnored var uploadDelay: Double = 1.5

    public init(http: HTTPSending, baseURL: URL, device: String, settings: SettingsStore, library: LibraryStore, defaults: UserDefaults) {
        client = SyncClient(http: http, baseURL: baseURL, device: String(device.prefix(80)))
        self.settings = settings
        self.library = library
        self.defaults = defaults
        code = defaults.string(forKey: Keys.code)
        library.onChange = { [weak self] in self?.changed() }
        settings.onChange = { [weak self] in self?.changed() }
    }

    /// While the app is in front: now and every five minutes.
    public func resume() {
        if loop != nil { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.syncNow()
                try? await Task.sleep(nanoseconds: 300_000_000_000)
            }
        }
    }

    public func pause() {
        loop?.cancel()
        loop = nil
    }

    /// Another login (or none): its setup is fetched before anything is uploaded.
    public func loginChanged() {
        upload?.cancel()
        linked = false
        if settings.credentials != nil { Task { await syncNow() } }
    }

    public func syncNow() async {
        // One step at a time.
        while let running { await running.value }
        guard settings.credentials != nil else { return }
        let task = Task {
            busy = true
            do {
                try await step()
                error = nil
                lastSynced = Date()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
            running = nil
        }
        running = task
        await task.value
    }

    private func changed() {
        guard linked else { return }
        upload?.cancel()
        upload = Task { [weak self, uploadDelay] in
            try? await Task.sleep(nanoseconds: UInt64(uploadDelay * 1_000_000_000))
            if !Task.isCancelled { await self?.syncNow() }
        }
    }

    private func step() async throws {
        guard let creds = settings.credentials else { return }
        let key = await key(for: creds)
        let account = String(key.prefix(16))
        if defaults.string(forKey: Keys.account) != account {
            // Another login on this device: its setup has nothing to do with the last one's.
            defaults.set(account, forKey: Keys.account)
            for k in [Keys.revision, Keys.fingerprint, Keys.code] { defaults.removeObject(forKey: k) }
            code = nil
        }
        let known = defaults.object(forKey: Keys.revision) as? Int
        let fetched = try await client.mine(key, since: known)
        // Signed out or in as someone else while waiting: this answer isn't for them.
        guard settings.credentials == creds else { throw CancellationError() }
        let local = current()
        let localChanged = local.fingerprint != defaults.string(forKey: Keys.fingerprint)
        switch fetched {
        case .notFound:
            try await save(creds, key, nil, local)
        case .unchanged:
            if localChanged { try await save(creds, key, known, local) }
        case .found(let saved):
            if known == nil && local.library.isEmpty || known != nil && !localChanged {
                // Fresh here, or changed only elsewhere: take what's saved.
                apply(saved.data)
                record(saved.code, saved.revision, saved.data)
            } else {
                // Changed here too: keep both.
                let merged = SyncPayload(library: saved.data.library.merged(with: local.library), settings: saved.data.settings)
                apply(merged)
                if merged == saved.data { record(saved.code, saved.revision, merged) } else { try await save(creds, key, saved.revision, merged) }
            }
        }
        linked = true
    }

    private func save(_ creds: Credentials, _ key: String, _ base: Int?, _ payload: SyncPayload, retry: Bool = true) async throws {
        let answer = try await client.save(key, base: base, payload)
        guard settings.credentials == creds else { throw CancellationError() }
        switch answer {
        case .ok(let code, let revision):
            record(code, revision, payload)
        case .conflict(let now):
            // Saved from another device in the meantime: add ours to that.
            let merged = SyncPayload(library: now.data.library.merged(with: payload.library), settings: now.data.settings)
            apply(merged)
            if retry { try await save(creds, key, now.revision, merged, retry: false) } else { record(now.code, now.revision, now.data) }
        }
    }

    private func current() -> SyncPayload {
        var lib = library.library
        lib.recent = []
        return SyncPayload(library: lib, settings: settings.synced)
    }

    private func apply(_ payload: SyncPayload) {
        var lib = payload.library
        lib.recent = library.library.recent
        library.replace(lib)
        settings.replaceSynced(payload.settings)
    }

    /// [payload] is what's saved as [revision]; anything different here later is a change to upload.
    private func record(_ code: String, _ revision: Int, _ payload: SyncPayload) {
        defaults.set(revision, forKey: Keys.revision)
        defaults.set(code, forKey: Keys.code)
        // As this device would write it: settings missing from it have their defaults here.
        var same = payload
        same.library.recent = []
        same.settings = SettingsStore.initial.merging(payload.settings) { _, new in new }
        defaults.set(same.fingerprint, forKey: Keys.fingerprint)
        self.code = code
    }

    private func key(for creds: Credentials) async -> String {
        if let key, key.creds == creds { return key.value }
        let value = await Task.detached { SyncKey.forLogin(creds) }.value
        key = (creds, value)
        return value
    }

    private enum Keys {
        static let account = "sync.account"
        static let revision = "sync.revision"
        static let fingerprint = "sync.fingerprint"
        static let code = "sync.code"
    }
}
