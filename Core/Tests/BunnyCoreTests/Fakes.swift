import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BunnyCore

final class FakeHTTP: HTTPSending, @unchecked Sendable {
    private let answer: @Sendable (URLRequest) -> (String, Int)
    init(_ answer: @escaping @Sendable (URLRequest) -> (String, Int)) { self.answer = answer }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (body, status) = answer(request)
        return (Data(body.utf8), status)
    }
}

/// Same API as the sync server (server/sync_server.py in the Android repo), in memory.
final class FakeSyncServer: HTTPSending, @unchecked Sendable {
    private let lock = NSLock()
    private var saved: [String: (revision: Int, data: [String: Any])] = [:]
    private var puts = 0
    private var keys: [Credentials: String] = [:]
    var offline = false

    var uploads: Int { lock.withLock { puts } }
    func data(_ creds: Credentials) -> [String: Any]? {
        let key = key(creds)
        return lock.withLock { saved[key]?.data }
    }
    /// Worked out once per login: it takes a moment (on purpose).
    private func key(_ creds: Credentials) -> String {
        lock.withLock {
            if let key = keys[creds] { return key }
            let key = SyncKey.forLogin(creds)
            keys[creds] = key
            return key
        }
    }
    func library(_ creds: Credentials) -> [String: Any] { data(creds)?["library"] as? [String: Any] ?? [:] }

    /// A save from another device.
    func put(_ creds: Credentials, _ json: String) {
        let data = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        let key = key(creds)
        lock.withLock { saved[key] = ((saved[key]?.revision ?? 0) + 1, data) }
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        try lock.withLock {
            if offline { throw AppError("offline") }
            let key = String(request.value(forHTTPHeaderField: "Authorization")!.dropFirst("Bearer ".count))
            let current = saved[key]
            if request.httpMethod == "PUT" {
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                if let current, body["baseRevision"] as? Int != current.revision { return (try profile(current), 409) }
                puts += 1
                let revision = (current?.revision ?? 0) + 1
                saved[key] = (revision, body["data"] as! [String: Any])
                return (Data(#"{"code":"ABCDEFGH","revision":\#(revision)}"#.utf8), 200)
            }
            guard let current else { return (Data(), 404) }
            let since = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "since" }?.value.flatMap(Int.init)
            if let since, since >= current.revision { return (Data(), 304) }
            return (try profile(current), 200)
        }
    }

    private func profile(_ p: (revision: Int, data: [String: Any])) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["code": "ABCDEFGH", "revision": p.revision, "updatedAt": 1, "data": p.data])
    }
}

func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Waits for something that happens in the background.
@MainActor
func eventually(_ what: String, timeout: Double = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > end { return XCTFail("never happened: \(what)", file: file, line: line) }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
}
