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
    nonisolated(unsafe) static var downloads: [String] = []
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
        downloads = []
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

    /// The labels and the content of a one-go upload.
    private var parts: (json: Data, content: Data)? {
        let body = body
        let gap = Data("\r\n\r\n".utf8)
        guard
            let boundary = request.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last,
            let json = body.range(of: gap),
            let middle = body.range(of: Data("\r\n--\(boundary)\r\n".utf8), in: json.upperBound..<body.endIndex),
            let content = body.range(of: gap, in: middle.upperBound..<body.endIndex),
            let end = body.range(of: Data("\r\n--\(boundary)--".utf8), options: .backwards)
        else { return nil }
        return (body[json.upperBound..<middle.lowerBound], Data(body[content.upperBound..<end.lowerBound]))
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
                Self.downloads.append(id)
                return Self.files[id].map { (200, [:], $0.data) } ?? reply(["error": ["message": "File not found"]], 404)
            case "POST":
                let sent = value("uploadType") == "multipart" ? parts : nil
                let new = (try? JSONSerialization.jsonObject(with: sent?.json ?? body)) as? [String: Any] ?? [:]
                let isUpload = value("uploadType") == "resumable"
                if isUpload || sent != nil {
                    Self.beforeUpload?()
                }
                let labels = new["appProperties"] as? [String: String] ?? [:]
                let added = Self.add(name: new["name"] as? String ?? "", labels: labels, data: sent?.content ?? Data())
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
        let provider = GoogleDriveSyncProvider(client: client, cache: Self.makeCache())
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

    private static func makeCache() -> SnapshotCache {
        .init(folder: FileManager.default.temporaryDirectory.appendingPathComponent("Cache-\(UUID().uuidString)", isDirectory: true))
    }

    private static func snapshot(_ titles: [String], revision: Int = 1) -> Data {
        let library = titles.map { SyncTestFixtures.makeLibraryManga(mangaId: $0) }
        // text that looks like the places where a snapshot is cut
        let history = titles.map { SyncTestFixtures.makeHistory(mangaId: $0, chapterId: $0 == "manga-7" ? "[{\"é\"},{ ]" : "1") }
        let envelope = SyncEnvelope(
            revision: revision, deviceId: "device", deviceName: "Phone", updatedAt: SyncTestFixtures.date(Double(revision)),
            backup: SyncTestFixtures.makeBackup(library: library, history: history)
        )
        return (try? SyncEnvelopeCodec.encode(envelope, compress: false)) ?? Data()
    }

    @Test func patchesRebuildTheExactSnapshot() throws {
        let titles = (1...300).map { "manga-\($0)" }
        let old = Self.snapshot(titles)
        #expect(SnapshotPatch.items(in: old) >= 600)
        #expect(SnapshotPatch(from: old, to: old).items == 0)
        let versions: [[String]] = [
            titles + ["new"], ["new"] + titles, Array(titles.dropFirst()), Array(titles.dropLast()), titles.reversed(), [], ["other"],
            titles.map { $0 == "manga-150" ? "changed" : $0 }
        ]
        for (index, version) in versions.enumerated() {
            let new = Self.snapshot(version, revision: index + 2)
            for (from, to) in [(old, new), (new, old), (Data(), new)] {
                let sent = try JSONEncoder().encode(SnapshotPatch(from: from, to: to))
                #expect(try JSONDecoder().decode(SnapshotPatch.self, from: sent).apply(to: from) == to)
            }
        }
        let small = SnapshotPatch(from: old, to: Self.snapshot(titles + ["new"], revision: 2))
        #expect(small.items == 2) // one in the library and one in the history
        #expect(try JSONEncoder().encode(small).count < old.count / 20)
        #expect(throws: SyncError.self) { try small.apply(to: Self.snapshot(["other"])) }
    }

    @Test func onlySendsAndGetsWhatChanged() async throws {
        let client = try await makeClient()
        nonisolated(unsafe) var events: [SyncProgressEvent] = []
        let lock = NSLock()
        let report: @Sendable (SyncProgressEvent) -> Void = { event in lock.withLock { events.append(event) } }
        let phone = GoogleDriveSyncProvider(client: client, cache: Self.makeCache(), report: report)
        let tablet = GoogleDriveSyncProvider(client: client, cache: Self.makeCache(), report: report)
        var titles = (1...200).map { "manga-\($0)" }
        func send(_ provider: GoogleDriveSyncProvider, _ revision: Int) async throws -> SyncSnapshotMetadata {
            let data = try SyncEnvelopeCodec.gzipCompress(Self.snapshot(titles, revision: revision))
            return try await provider.uploadSnapshot(.init(
                revision: revision, deviceId: "device", deviceName: "Phone", schemaVersion: 1,
                checksum: SyncEnvelopeCodec.sha256Hex(data), fileName: "snapshot", data: data
            ))
        }
        func get(_ provider: GoogleDriveSyncProvider, _ metadata: SyncSnapshotMetadata) async throws -> Data {
            try SyncEnvelopeCodec.unpack(await provider.downloadSnapshot(metadata: metadata))
        }

        let full = try await send(phone, 1)
        #expect(FakeGoogle.files[full.id]?.labels["base"] == nil)
        #expect(try await get(tablet, full) == Self.snapshot(titles))

        titles.append("one more")
        events = []
        let small = try await send(phone, 2)
        #expect(FakeGoogle.files[small.id]?.labels["base"] == full.id)
        #expect(FakeGoogle.files[small.id]!.data.count < FakeGoogle.files[full.id]!.data.count / 2)
        #expect(events.first == .sending(0, 2) && events.last == .sending(2, 2))
        FakeGoogle.downloads = []
        events = []
        #expect(try await get(tablet, small) == Self.snapshot(titles, revision: 2))
        #expect(FakeGoogle.downloads == [small.id])
        #expect(events.first == .getting(0, 2) && events.last == .getting(2, 2))
        #expect(try await get(phone, small) == Self.snapshot(titles, revision: 2))
        #expect(FakeGoogle.downloads == [small.id]) // the phone already had it

        // both devices keep going, and a new one gets everything it needs
        for revision in 3...30 {
            titles.append("manga \(revision)")
            let provider = revision.isMultiple(of: 2) ? phone : tablet
            let latest = try #require(await provider.fetchLatestMetadata())
            _ = try await get(provider, latest)
            _ = try await send(provider, revision)
            _ = try await provider.pruneSnapshots(keepLatest: 3)
        }
        let latest = try #require(await phone.fetchLatestMetadata())
        #expect(latest.revision == 30)
        #expect(FakeGoogle.files.values.filter { $0.labels["dokuha"] == "library" }.count < 32)
        #expect(FakeGoogle.files.values.contains { $0.labels["revision"] == "22" && $0.labels["base"] == nil })
        let newDevice = GoogleDriveSyncProvider(client: client, cache: Self.makeCache(), report: report)
        #expect(try await get(newDevice, latest) == Self.snapshot(titles, revision: 30))

        // a device that remembers something wrong starts over
        let broken = Self.makeCache()
        let before = try #require(FakeGoogle.files[latest.id]?.labels["base"])
        broken.save(Data("[]".utf8), id: before)
        let confused = GoogleDriveSyncProvider(client: client, cache: broken, report: report)
        #expect(try await get(confused, latest) == Self.snapshot(titles, revision: 30))

        // when someone removes a file by hand, sync goes on from the last snapshot that is still whole
        FakeGoogle.files[before] = nil
        let whole = try #require(await phone.fetchLatestMetadata())
        #expect(whole.revision < 29)
        _ = try await get(phone, whole)
        let healed = try await send(phone, 31)
        #expect(try await get(tablet, healed) == Self.snapshot(titles, revision: 31))
    }

    @Test func twoDevicesEndUpWithTheSameLibrary() async throws {
        let client = try await makeClient()
        let phone = Device(client, cache: Self.makeCache(), manga: (1...100).map { "p\($0)" })
        let tablet = Device(client, cache: Self.makeCache(), manga: ["t1"])
        try await phone.engine.syncNow()
        #expect(try await tablet.engine.syncNow().action == .merged)
        #expect(try await phone.engine.syncNow().action == .pulled)
        #expect(await phone.source.titles == tablet.source.titles)
        #expect(await phone.source.titles.count == 101)

        await phone.source.add("p101")
        phone.changes.recordLibraryAddition(mangaId: .init(sourceKey: "mangadex", mangaKey: "p101"), at: SyncTestFixtures.date(7_000))
        try await phone.engine.syncNow()
        #expect(FakeGoogle.files.values.contains { $0.labels["base"] != nil })
        #expect(try await tablet.engine.syncNow().action == .pulled)
        #expect(await tablet.source.titles.contains("p101"))
        #expect(try await tablet.engine.syncNow().action == .upToDate)
    }

    private struct Device {
        let source: Library
        let changes: SyncTombstoneStore
        let engine: SyncEngine

        init(_ client: GoogleDriveClient, cache: SnapshotCache, manga: [String]) {
            let configuration = SyncConfiguration(userDefaults: UserDefaults(suiteName: "Sync-\(UUID().uuidString)")!)
            configuration.isEnabled = true
            configuration.providerId = GoogleDriveSyncProvider.id
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Device-\(UUID().uuidString)", isDirectory: true)
            source = Library(manga)
            changes = SyncTombstoneStore(fileURL: folder.appendingPathComponent("changes.json"), recordingEnabledProvider: { true })
            engine = SyncEngine(
                configuration: configuration,
                keychain: InMemoryKeychainStore(),
                driveProvider: GoogleDriveSyncProvider(client: client, cache: cache),
                tombstoneStore: changes,
                logStore: SyncLogStore(fileURL: folder.appendingPathComponent("log.json")),
                snapshotSource: source,
                snapshotApplier: source,
                nowProvider: { SyncTestFixtures.date(8_000) }
            )
        }
    }

    private actor Library: SyncSnapshotSource, SyncSnapshotApplier {
        private var backup: Backup

        init(_ titles: [String]) {
            backup = SyncTestFixtures.makeBackup(
                library: titles.map { SyncTestFixtures.makeLibraryManga(mangaId: $0) },
                manga: titles.map { SyncTestFixtures.makeManga(id: $0) }
            )
        }

        var titles: Set<String> { Set((backup.library ?? []).map(\.mangaId)) }

        func add(_ title: String) {
            backup.library?.append(SyncTestFixtures.makeLibraryManga(mangaId: title))
            backup.manga?.append(SyncTestFixtures.makeManga(id: title))
        }

        func captureBackup(includeSettings: Bool) async -> Backup { backup }

        func applyMerged(_ envelope: SyncEnvelope) async throws -> Bool {
            backup = envelope.backup
            return true
        }

        func replaceAll(with envelope: SyncEnvelope) async throws {
            backup = envelope.backup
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
