//
//  GoogleDriveSyncProvider.swift
//  Aidoku
//
//  Fork: keeps the library's sync snapshots in the user's Google Drive. Most of them only hold what changed since
//  the one before, and every so often there is a full one.
//

import Foundation

struct GoogleDriveSyncProvider: SyncStorageProvider {
    static let id = "googledrive"
    /// How many changes in a row build on a full snapshot. A new device has to get all of them.
    static let maxSteps = 20
    /// Old files are removed a few at a time, so most syncs don't have to.
    private static let pruneSize = 5
    private static let listSize = 200

    let providerId = Self.id
    var client = GoogleDriveClient.shared
    var cache = SnapshotCache.shared
    var report: @Sendable (SyncProgressEvent) -> Void = SyncProgress.report

    /// A file on Drive.
    private struct Entry {
        let metadata: SyncSnapshotMetadata
        /// The snapshot these changes belong to. Nil for a full snapshot.
        let base: String?
        let step: Int
        let items: Int

        var id: String { metadata.id }

        init?(_ file: GoogleDriveClient.File) {
            guard let labels = file.appProperties, let revision = labels["revision"].flatMap({ Int($0) }) else { return nil }
            metadata = .init(
                id: file.id,
                revision: revision,
                deviceId: labels["device"] ?? "",
                deviceName: labels["deviceName"] ?? "",
                schemaVersion: labels["schema"].flatMap { Int($0) } ?? 1,
                checksum: labels["checksum"] ?? "",
                fileName: file.name ?? "",
                sizeBytes: file.size.flatMap { Int($0) },
                createdAt: file.created,
                updatedAt: file.created
            )
            base = labels["base"]
            step = labels["step"].flatMap { Int($0) } ?? 0
            items = labels["items"].flatMap { Int($0) } ?? 1
        }

        /// Newest first. When two devices saved the same revision, the first one saved counts.
        static func isBefore(_ first: Entry, _ second: Entry) -> Bool {
            let (first, second) = (first.metadata, second.metadata)
            if first.revision != second.revision {
                return first.revision > second.revision
            }
            if first.createdAt != second.createdAt {
                return first.createdAt < second.createdAt
            }
            return first.id < second.id
        }
    }

    /// Everything on Drive.
    private struct Listing {
        private let entries: [String: Entry]
        /// The snapshots that can still be put together, newest first.
        let usable: [Entry]

        init(_ files: [GoogleDriveClient.File]) {
            let entries = Dictionary(files.compactMap(Entry.init).map { ($0.id, $0) }) { first, _ in first }
            self.entries = entries
            usable = entries.values
                .filter { Self.chain(to: $0.id, in: entries) != nil }
                .sorted(by: Entry.isBefore)
        }

        /// The files that make up a snapshot, oldest first. Nil when one is missing.
        func chain(to id: String, after known: String? = nil) -> [Entry]? {
            Self.chain(to: id, after: known, in: entries)
        }

        func unneeded(keeping count: Int) -> [String] {
            let needed = Set(usable.prefix(count).flatMap { chain(to: $0.id) ?? [] }.map(\.id))
            return entries.keys.filter { !needed.contains($0) }
        }

        private static func chain(to id: String, after known: String? = nil, in entries: [String: Entry]) -> [Entry]? {
            var chain: [Entry] = []
            var next: String? = id
            while let id = next, id != known {
                guard let entry = entries[id], chain.count <= entries.count else { return nil }
                chain.insert(entry, at: 0)
                next = entry.base
            }
            return chain
        }
    }

    func healthCheck() async throws -> SyncHealthStatus {
        let account = try await client.account()
        return .init(isReachable: true, isAuthenticated: true, collectionReady: true, message: account, serverVersion: nil)
    }

    func fetchLatestMetadata() async throws -> SyncSnapshotMetadata? {
        try await listing().usable.first?.metadata
    }

    func listSnapshots(limit: Int) async throws -> [SyncSnapshotMetadata] {
        try await listing().usable.prefix(limit).map(\.metadata)
    }

    func downloadSnapshot(metadata: SyncSnapshotMetadata) async throws -> Data {
        let known = cache.load()
        if let known, known.id == metadata.id {
            return known.data
        }
        let listing = try await listing()
        var data: Data?
        if let known, let changes = listing.chain(to: metadata.id, after: known.id), changes.first?.base == known.id {
            do {
                data = try await build(changes, on: known.data)
            } catch is SyncError {
                // what this device remembers doesn't fit, so start from the full snapshot
            }
        }
        if data == nil {
            guard let chain = listing.chain(to: metadata.id) else {
                throw SyncError.corruptedSnapshot("Part of the snapshot is missing from Google Drive.")
            }
            data = try await build(chain, on: Data())
        }
        cache.save(data ?? Data(), id: metadata.id)
        return data ?? Data()
    }

    func uploadSnapshot(_ request: SyncUploadRequest) async throws -> SyncSnapshotMetadata {
        async let folder = client.folder()
        let latest = try await listing().usable.first
        if let latest, latest.metadata.revision >= request.revision {
            throw SyncError.revisionConflict(expectedRevision: request.revision)
        }
        let snapshot = try SyncEnvelopeCodec.unpack(request.data)
        var content = request.data
        var labels = [
            "dokuha": "library",
            "revision": "\(request.revision)",
            "schema": "\(request.schemaVersion)",
            "checksum": request.checksum,
            "device": request.deviceId,
            "deviceName": String(request.deviceName.prefix(25)) // Drive allows 124 bytes for a label
        ]
        var items = SnapshotPatch.items(in: snapshot)
        if let latest, latest.step < Self.maxSteps, let known = cache.load(), known.id == latest.id {
            let patch = SnapshotPatch(from: known.data, to: snapshot)
            let changes = try SyncEnvelopeCodec.gzipCompress(JSONEncoder().encode(patch))
            if changes.count < request.data.count / 2 {
                content = changes
                items = patch.items
                labels["schema"] = "\(SnapshotPatch.schemaVersion)"
                labels["checksum"] = SyncEnvelopeCodec.sha256Hex(changes)
                labels["base"] = latest.id
                labels["step"] = "\(latest.step + 1)"
            }
        }
        let total = max(1, items)
        labels["items"] = "\(total)"
        report(.sending(0, total))
        let uploaded = try await client.upload(
            content,
            name: "Library \(request.revision)\(labels["base"] == nil ? "" : " changes").aidoku.gz",
            type: "application/gzip",
            labels: labels,
            folder: folder
        ) { [report] in
            report(.sending(Int($0 * Double(total)), total))
        }
        guard let entry = Entry(uploaded) else {
            throw SyncError.corruptedSnapshot("Google Drive lost the snapshot's labels.")
        }
        // Drive can't refuse a second file with the same revision, so look again and give way if another device was first
        let same = try await listing().usable.first { $0.metadata.revision == request.revision }
        if let same, same.id != entry.id, Entry.isBefore(same, entry) {
            try await client.delete(entry.id)
            throw SyncError.revisionConflict(expectedRevision: request.revision)
        }
        cache.save(snapshot, id: entry.id)
        report(.sending(total, total))
        return entry.metadata
    }

    func deleteSnapshot(id: String) async throws {
        try await client.delete(id)
    }

    /// Changes need the snapshots before them, so those stay too.
    func pruneSnapshots(keepLatest: Int) async throws -> Int? {
        let unneeded = try await listing().unneeded(keeping: keepLatest)
        guard unneeded.count >= Self.pruneSize else { return 0 }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in unneeded {
                group.addTask { try await client.delete(id) }
            }
            try await group.waitForAll()
        }
        return unneeded.count
    }

    private func listing() async throws -> Listing {
        try await .init(client.files(["dokuha": "library"], limit: Self.listSize))
    }

    /// Gets the files, all at once, and puts them together.
    private func build(_ chain: [Entry], on known: Data) async throws -> Data {
        let total = chain.reduce(0) { $0 + $1.items }
        let counter = Counter(chain.map(\.items)) { [report] in report(.getting($0, total)) }
        report(.getting(0, total))
        let files = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for (index, entry) in chain.enumerated() {
                group.addTask {
                    let data = try await get(entry.metadata) { counter.set($0, at: index) }
                    counter.set(1, at: index)
                    return (index, data)
                }
            }
            return try await group.reduce(into: [Int: Data]()) { $0[$1.0] = $1.1 }
        }
        var data = known
        for (index, entry) in chain.enumerated() {
            let content = try SyncEnvelopeCodec.unpack(files[index] ?? Data())
            if entry.base == nil {
                data = content
            } else if let patch = try? JSONDecoder().decode(SnapshotPatch.self, from: content) {
                data = try patch.apply(to: data)
            } else {
                throw SyncError.corruptedSnapshot("Unable to read the changes in \(entry.metadata.fileName).")
            }
        }
        return data
    }

    private func get(_ metadata: SyncSnapshotMetadata, progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        let file = try await client.download(metadata.id, progress: progress)
        defer { file.removeItem() }
        let data = try Data(contentsOf: file)
        let checksum = SyncEnvelopeCodec.sha256Hex(data)
        guard metadata.checksum.isEmpty || checksum == metadata.checksum else {
            throw SyncError.checksumMismatch(expected: metadata.checksum, actual: checksum)
        }
        return data
    }

    /// Adds up the progress of several downloads.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private let items: [Int]
        private let report: @Sendable (Int) -> Void
        private var parts: [Double]
        private var last = 0

        init(_ items: [Int], report: @escaping @Sendable (Int) -> Void) {
            self.items = items
            self.report = report
            parts = items.map { _ in 0 }
        }

        func set(_ part: Double, at index: Int) {
            lock.withLock {
                parts[index] = max(parts[index], part)
                let done = Int(zip(parts, items).reduce(0) { $0 + $1.0 * Double($1.1) } + 0.001)
                if done > last {
                    last = done
                    report(done)
                }
            }
        }
    }
}
