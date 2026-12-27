//
//  SnapshotCache.swift
//  Aidoku
//
//  Fork: remembers the library snapshot this device synced last, so only the changes after it are needed.
//

import Foundation

final class SnapshotCache: @unchecked Sendable {
    static let shared = SnapshotCache()

    private let folder: URL
    private let lock = NSLock()

    init(folder: URL = FileManager.default.cachesDirectory.appendingPathComponent("DriveSnapshot", isDirectory: true)) {
        self.folder = folder
    }

    /// The name is the snapshot's ID on Google Drive.
    func load() -> (id: String, data: Data)? {
        lock.withLock {
            guard let file = folder.contents.first, let data = try? Data(contentsOf: file) else { return nil }
            return (file.lastPathComponent, data)
        }
    }

    func save(_ data: Data, id: String) {
        lock.withLock {
            folder.removeItem()
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: folder.appendingPathComponent(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func clear() {
        lock.withLock { folder.removeItem() }
    }
}
