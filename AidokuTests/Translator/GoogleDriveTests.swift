//
//  GoogleDriveTests.swift
//  AidokuTests
//

@testable import Aidoku
import Foundation
import Testing

/// Answers like Google does, and keeps the files in memory.
private final class FakeGoogle: URLProtocol {
    struct Stored {
        var name: String
        var labels: [String: String]
        var data = Data()
        let created: Int
    }

    nonisolated(unsafe) static var files: [String: Stored] = [:]
    nonisolated(unsafe) static var tokenRequests: [String] = []
    nonisolated(unsafe) static var isRevoked = false
    nonisolated(unsafe) static var refusesFirstToken = false
    nonisolated(unsafe) static var failure: (status: Int, reason: String)?
    nonisolated(unsafe) static var beforeUpload: (() -> Void)?
    private nonisolated(unsafe) static var count = 0
    private static let lock = NSRecursiveLock()

    static func reset() {
        files = [:]
        tokenRequests = []
        isRevoked = false
        refusesFirstToken = false
        failure = nil
        beforeUpload = nil
        count = 0
    }

    static func add(name: String, labels: [String: String], data: Data = Data()) -> String {
        count += 1
        files["file\(count)"] = .init(name: name, labels: labels, data: data, created: count)
        return "file\(count)"
    }

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGoogle.self]
        return URLSession(configuration: configuration)
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let (status, headers, data) = Self.lock.withLock { answer() }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private var body: Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 {
            data.append(buffer, count: read)
        }
        return data
    }

    private static func json(_ id: String) -> [String: Any] {
        let file = files[id]!
        let time = String(format: "2026-12-27T10:%02d:00.000Z", file.created)
        return ["id": id, "name": file.name, "size": "\(file.data.count)", "createdTime": time, "appProperties": file.labels]
    }

    private func reply(_ object: Any, _ status: Int = 200) -> (Int, [String: String], Data) {
        (status, [:], (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    private func answer() -> (Int, [String: String], Data) {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }

        if url.host == "oauth2.googleapis.com" {
            Self.tokenRequests.append(String(data: body, encoding: .utf8) ?? "")
            guard !Self.isRevoked else { return reply(["error": "invalid_grant"], 400) }
            let answer: [String: Any] = [
                "access_token": "token\(Self.tokenRequests.count)", "expires_in": 3599, "refresh_token": "keep", "scope": GoogleDriveAuth.scope
            ]
            return reply(answer)
        }
        let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
        guard token.hasPrefix("Bearer token"), !(Self.refusesFirstToken && token == "Bearer token1") else {
            return reply(["error": ["message": "Invalid Credentials"]], 401)
        }
        if let failure = Self.failure {
            return reply(["error": ["message": "No.", "errors": [["reason": failure.reason]]]], failure.status)
        }
        let id = url.lastPathComponent
        switch request.httpMethod ?? "GET" {
            case "GET" where id == "about":
                return reply(["user": ["emailAddress": "reader@example.com"]])
            case "GET" where id == "files":
                let wanted = (value("q") ?? "").components(separatedBy: " and appProperties").compactMap { part -> (String, String)? in
                    let words = part.components(separatedBy: "'")
                    return words.count >= 4 ? (words[1], words[3]) : nil
                }
                let found = Self.files
                    .filter { file in wanted.allSatisfy { file.value.labels[$0.0] == $0.1 } }
                    .sorted { $0.value.created > $1.value.created }
                return reply(["files": found.map { Self.json($0.key) }])
            case "GET":
                return Self.files[id].map { (200, [:], $0.data) } ?? reply(["error": ["message": "File not found"]], 404)
            case "POST":
                let new = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                let isUpload = value("uploadType") == "resumable"
                if isUpload {
                    Self.beforeUpload?()
                }
                let added = Self.add(name: new["name"] as? String ?? "", labels: new["appProperties"] as? [String: String] ?? [:])
                return isUpload
                    ? (200, ["Location": "https://www.googleapis.com/upload/drive/v3/files/\(added)"], Data())
                    : reply(Self.json(added))
            case "PUT":
                Self.files[id]?.data = body
                return reply(Self.json(id))
            case "DELETE":
                return Self.files.removeValue(forKey: id) != nil ? (204, [:], Data()) : reply([:], 404)
            default:
                return reply([:], 400)
        }
    }
}

@MainActor
@Suite(.serialized)
struct GoogleDriveTests {
    private static let clientID = "123456-abc9.apps.googleusercontent.com"

    private func makeClient() async throws -> GoogleDriveClient {
        FakeGoogle.reset()
        let defaults = UserDefaults(suiteName: "GoogleDriveTests-\(UUID().uuidString)")!
        let auth = GoogleDriveAuth(keychain: InMemoryKeychainStore(), defaults: defaults, session: FakeGoogle.session)
        try await auth.signIn(.init(clientID: Self.clientID), code: "4/a+b=")
        await auth.setEmail("reader@example.com")
        return .init(auth: auth, session: FakeGoogle.session, retryDelay: 1_000_000)
    }

    private func makeStore() -> TranslationStore {
        .init(directory: FileManager.default.temporaryDirectory.appendingPathComponent("Drive-\(UUID().uuidString)", isDirectory: true))
    }

    private func makeDrive(_ client: GoogleDriveClient, _ store: TranslationStore) -> ChapterDrive {
        .init(client: client, store: store, defaults: UserDefaults(suiteName: "Drive-\(UUID().uuidString)")!) { true }
    }

    private func save(_ text: String, _ chapter: ChapterIdentifier, in store: TranslationStore) throws {
        let folder = try store.temporaryFolder()
        for page in 1...3 {
            try Data("\(text) \(page)".utf8).write(to: folder.appendingPathComponent(TranslationStore.fileName(page)))
        }
        try store.save(from: folder, pages: 3, missing: 1, name: "Series - Ch 1", for: chapter)
    }

    @Test func signInAsksOnlyForItsOwnFiles() throws {
        #expect(GoogleDriveAuth.isClientID(Self.clientID))
        #expect(!GoogleDriveAuth.isClientID("AIzaSyabc") && !GoogleDriveAuth.isClientID("https://\(Self.clientID)"))
        let request = GoogleDriveAuth.Request(clientID: Self.clientID)
        let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(query["scope"] == "https://www.googleapis.com/auth/drive.file")
        #expect(query["code_challenge_method"] == "S256" && query["code_challenge"]?.count == 43)
        #expect(!request.url.absoluteString.contains(request.verifier))
        #expect(query["redirect_uri"] == "com.googleusercontent.apps.123456-abc9:/oauth2redirect")

        let good = URL(string: "\(request.redirectURI)?state=\(request.state)&code=4/abc")!
        #expect(try request.code(from: good) == "4/abc")
        #expect(throws: GoogleDriveError.self) { try request.code(from: URL(string: "\(request.redirectURI)?state=other&code=4/abc")!) }
        #expect(throws: GoogleDriveError.cancelled) {
            try request.code(from: URL(string: "\(request.redirectURI)?state=\(request.state)&error=access_denied")!)
        }
    }

    @Test func keepsTheSignInFresh() async throws {
        let client = try await makeClient()
        #expect(FakeGoogle.tokenRequests.first?.contains("code=4%2Fa%2Bb%3D") == true)
        #expect(FakeGoogle.tokenRequests.first?.contains("client_secret") == false)
        FakeGoogle.refusesFirstToken = true
        #expect(try await client.account() == "reader@example.com")
        #expect(FakeGoogle.tokenRequests.count == 2)

        for (reason, error) in [("storageQuotaExceeded", GoogleDriveError.full), ("accessNotConfigured", .apiOff)] {
            FakeGoogle.failure = (403, reason)
            await #expect(throws: error) { try await client.account() }
        }
        FakeGoogle.failure = nil
        FakeGoogle.isRevoked = true
        await client.auth.forgetAccessToken()
        await #expect(throws: GoogleDriveError.signedOut) { try await client.account() }
        #expect(client.auth.email == nil)
    }

    @Test func anotherDeviceGetsTheChapter() async throws {
        let client = try await makeClient()
        let chapter = ChapterIdentifier(sourceKey: "source", mangaKey: "manga", chapterKey: "1")
        let phone = makeStore()
        let tablet = makeStore()
        defer {
            phone.deleteAll()
            tablet.deleteAll()
        }
        #expect(try await makeDrive(client, tablet).fetch(chapter) == false)
        try save("first", chapter, in: phone)
        await makeDrive(client, phone).uploadWaiting()
        #expect(phone.info(for: chapter)?.driveID != nil)
        #expect(FakeGoogle.files.values.map(\.name).sorted() == ["Dokuha TL", "Series - Ch 1.cbz"])

        // a newer translation takes the place of the old one
        try save("second", chapter, in: phone)
        let drive = makeDrive(client, phone)
        await drive.uploadWaiting()
        #expect(drive.failure == nil && drive.waiting == 0)
        #expect(FakeGoogle.files.count == 2)

        #expect(try await makeDrive(client, tablet).fetch(chapter))
        let pages = try #require(tablet.pages(for: chapter))
        #expect(try pages.map { try String(contentsOf: $0, encoding: .utf8) } == ["second 1", "second 2", "second 3"])
        #expect(tablet.info(for: chapter)?.missing == 1)
        #expect(tablet.saved().allSatisfy { $0.info.driveID != nil }) // so it isn't sent back

        await makeDrive(client, tablet).delete(chapter)
        #expect(FakeGoogle.files.values.map(\.name) == ["Dokuha TL"])
    }

    @Test func onlyRemovesChaptersThatAreOnDrive() throws {
        let store = makeStore()
        defer { store.deleteAll() }
        let chapters = (1...4).map { ChapterIdentifier(sourceKey: "source", mangaKey: "manga", chapterKey: "\($0)") }
        for chapter in chapters {
            try save("text", chapter, in: store)
            Thread.sleep(forTimeInterval: 0.02)
        }
        for saved in store.saved() where saved.key != TranslationStore.key(for: chapters[1]) {
            store.setDriveID("id", for: saved)
        }
        store.touch(chapters[0])
        store.freeSpace(keeping: 2)
        let left = chapters.filter { store.info(for: $0) != nil }.map(\.chapterKey)
        #expect(left.contains("1") && left.contains("2") && !left.contains("3"))
    }

    @Test func librarySnapshotsNeverOverwriteEachOther() async throws {
        let client = try await makeClient()
        let provider = GoogleDriveSyncProvider(client: client)
        func request(_ revision: Int, _ text: String) -> SyncUploadRequest {
            let data = Data(text.utf8)
            return .init(
                revision: revision, deviceId: "device", deviceName: "A reader's very long iPhone name, 日本語日本語日本語", schemaVersion: 1,
                checksum: SyncEnvelopeCodec.sha256Hex(data), fileName: "snapshot", data: data
            )
        }
        #expect(try await provider.fetchLatestMetadata() == nil)
        let first = try await provider.uploadSnapshot(request(1, "one"))
        #expect(try await provider.downloadSnapshot(metadata: first) == Data("one".utf8))
        await #expect(throws: SyncError.revisionConflict(expectedRevision: 1)) { try await provider.uploadSnapshot(request(1, "late")) }

        // another device saves revision 2 while this one is uploading its own
        FakeGoogle.beforeUpload = {
            FakeGoogle.beforeUpload = nil
            _ = FakeGoogle.add(name: "Library 2", labels: ["dokuha": "library", "revision": "2", "checksum": "other"])
        }
        await #expect(throws: SyncError.revisionConflict(expectedRevision: 2)) { try await provider.uploadSnapshot(request(2, "two")) }
        #expect(try await provider.listSnapshots(limit: 10).map(\.checksum) == ["other", first.checksum])
        #expect(try await provider.uploadSnapshot(request(3, "three")).revision == 3)
        for (_, value) in FakeGoogle.files.values.flatMap(\.labels) {
            #expect(value.utf8.count <= 100)
        }
    }

    @Test func switchingToDriveStartsWithAFullMerge() async throws {
        let client = try await makeClient()
        let configuration = SyncConfiguration(userDefaults: UserDefaults(suiteName: "Sync-\(UUID().uuidString)")!)
        configuration.lastSyncedRevision = 7
        let engine = SyncEngine(
            configuration: configuration,
            keychain: InMemoryKeychainStore(),
            driveProvider: GoogleDriveSyncProvider(client: client)
        )
        #expect(!engine.usesGoogleDrive && engine.pocketBaseProvider != nil)
        await engine.setUsesGoogleDrive(true, account: "reader@example.com")
        #expect(engine.usesGoogleDrive && configuration.isEnabled && engine.pocketBaseProvider == nil)
        #expect(configuration.lastSyncedRevision == 0)
        #expect(await engine.checkHealth().isHealthy)
        await engine.setUsesGoogleDrive(false)
        #expect(!engine.usesGoogleDrive && !configuration.isEnabled)
    }
}
