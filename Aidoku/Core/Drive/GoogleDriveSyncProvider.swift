//
//  GoogleDriveSyncProvider.swift
//  Aidoku
//
//  Fork: keeps the library's sync snapshots in the user's Google Drive.
//

import Foundation

struct GoogleDriveSyncProvider: SyncStorageProvider {
    static let id = "googledrive"

    let providerId = Self.id
    var client = GoogleDriveClient.shared

    func healthCheck() async throws -> SyncHealthStatus {
        let account = try await client.account()
        return .init(isReachable: true, isAuthenticated: true, collectionReady: true, message: account, serverVersion: nil)
    }

    func fetchLatestMetadata() async throws -> SyncSnapshotMetadata? {
        try await listSnapshots(limit: 50).first
    }

    /// Newest first. When two devices saved the same revision, the first one saved counts.
    func listSnapshots(limit: Int) async throws -> [SyncSnapshotMetadata] {
        try await client.files(["dokuha": "library"], limit: limit)
            .compactMap(Self.metadata)
            .sorted(by: Self.isBefore)
    }

    func downloadSnapshot(metadata: SyncSnapshotMetadata) async throws -> Data {
        let file = try await client.download(metadata.id)
        defer { file.removeItem() }
        let data = try Data(contentsOf: file)
        let checksum = SyncEnvelopeCodec.sha256Hex(data)
        guard metadata.checksum.isEmpty || checksum == metadata.checksum else {
            throw SyncError.checksumMismatch(expected: metadata.checksum, actual: checksum)
        }
        return data
    }

    func uploadSnapshot(_ request: SyncUploadRequest) async throws -> SyncSnapshotMetadata {
        if let latest = try await fetchLatestMetadata(), latest.revision >= request.revision {
            throw SyncError.revisionConflict(expectedRevision: request.revision)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Snapshot-\(UUID().uuidString)")
        try request.data.write(to: file)
        defer { file.removeItem() }
        let uploaded = try await client.upload(file, name: "Library \(request.revision).aidoku.gz", type: "application/gzip", labels: [
            "dokuha": "library",
            "revision": "\(request.revision)",
            "schema": "\(request.schemaVersion)",
            "checksum": request.checksum,
            "device": request.deviceId,
            "deviceName": String(request.deviceName.prefix(25)) // Drive allows 124 bytes for a label
        ])
        guard let metadata = Self.metadata(uploaded) else {
            throw SyncError.corruptedSnapshot("Google Drive lost the snapshot's labels.")
        }
        // Drive can't refuse a second file with the same revision, so look again and give way if another device was first
        let same = try await listSnapshots(limit: 50).filter { $0.revision == request.revision }
        if let first = same.first, first.id != metadata.id, Self.isBefore(first, metadata) {
            try await client.delete(metadata.id)
            throw SyncError.revisionConflict(expectedRevision: request.revision)
        }
        return metadata
    }

    func deleteSnapshot(id: String) async throws {
        try await client.delete(id)
    }

    private static func isBefore(_ first: SyncSnapshotMetadata, _ second: SyncSnapshotMetadata) -> Bool {
        if first.revision != second.revision {
            return first.revision > second.revision
        }
        if first.createdAt != second.createdAt {
            return first.createdAt < second.createdAt
        }
        return first.id < second.id
    }

    private static func metadata(_ file: GoogleDriveClient.File) -> SyncSnapshotMetadata? {
        guard let labels = file.appProperties, let revision = labels["revision"].flatMap({ Int($0) }) else { return nil }
        return .init(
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
    }
}
