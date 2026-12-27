//
//  TranslationStore.swift
//  Aidoku
//
//  Fork: finished translated pages, kept on the device for offline reading.
//

import AidokuRunner
import CryptoKit
import Foundation

final class TranslationStore: @unchecked Sendable {
    static let shared = TranslationStore(
        directory: FileManager.default.applicationSupportDirectory.appendingPathComponent("Translations", isDirectory: true)
    )

    struct Info: Codable, Equatable, Sendable {
        /// Each translation gets its own folder, so image caches never show an older one.
        let folder: String
        let pages: Int
        let missing: Int
        var showsOriginal = false
        /// What the chapter is called on Google Drive.
        var name: String?
        /// The copy on Google Drive, once there is one.
        var driveID: String?
    }

    struct Saved: Equatable, Sendable {
        let key: String
        let info: Info
        let pages: URL
        let date: Date
    }

    let directory: URL
    private let lock = NSLock()
    private var changes = 0

    init(directory: URL) {
        self.directory = directory
    }

    static func identifier(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) -> ChapterIdentifier {
        .init(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
    }

    /// Goes up whenever what a chapter should show may have changed.
    var revision: Int {
        lock.lock()
        defer { lock.unlock() }
        return changes
    }

    func info(for chapter: ChapterIdentifier) -> Info? {
        lock.lock()
        defer { lock.unlock() }
        return readInfo(in: folder(for: chapter))
    }

    /// The translated pages, or nil when there are none or the user is looking at the original.
    func pages(for chapter: ChapterIdentifier) -> [URL]? {
        guard let info = info(for: chapter), !info.showsOriginal else { return nil }
        let folder = folder(for: chapter).appendingPathComponent(info.folder, isDirectory: true)
        let pages = (1...max(info.pages, 1)).map { folder.appendingPathComponent(Self.fileName($0)) }
        return pages.allSatisfy(\.exists) ? pages : nil
    }

    func setShowsOriginal(_ showsOriginal: Bool, for chapter: ChapterIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        let folder = folder(for: chapter)
        guard var info = readInfo(in: folder) else { return }
        info.showsOriginal = showsOriginal
        try? write(info, in: folder)
        changes += 1
    }

    /// Takes over a folder of finished pages made with `temporaryFolder()`.
    func save(
        from temporary: URL,
        pages: Int,
        missing: Int,
        name: String? = nil,
        driveID: String? = nil,
        for chapter: ChapterIdentifier
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        let folder = folder(for: chapter)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let info = Info(folder: UUID().uuidString, pages: pages, missing: missing, name: name, driveID: driveID)
        try FileManager.default.moveItem(at: temporary, to: folder.appendingPathComponent(info.folder, isDirectory: true))
        try write(info, in: folder)
        for old in folder.contents where old.isDirectory && old.lastPathComponent != info.folder {
            old.removeItem()
        }
        // they can be fetched from the computer again, so keep them out of device backups
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        changes += 1
    }

    func delete(_ chapter: ChapterIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        folder(for: chapter).removeItem()
        changes += 1
    }

    func deleteAll() {
        lock.lock()
        defer { lock.unlock() }
        directory.removeItem()
        changes += 1
    }

    /// Every translated chapter on this device, newest first.
    func saved() -> [Saved] {
        lock.lock()
        defer { lock.unlock() }
        return readSaved()
    }

    /// Does nothing if the chapter was translated again while it was being sent.
    func setDriveID(_ id: String, for saved: Saved) {
        lock.lock()
        defer { lock.unlock() }
        let folder = directory.appendingPathComponent(saved.key, isDirectory: true)
        guard var info = readInfo(in: folder), info.folder == saved.info.folder else { return }
        info.driveID = id
        try? write(info, in: folder)
        // sending a chapter is not the same as opening it, see freeSpace
        setDate(saved.date, in: folder)
    }

    /// Removes the chapters opened longest ago, but only ones that are on Google Drive.
    func freeSpace(keeping count: Int) {
        lock.lock()
        defer { lock.unlock() }
        for chapter in readSaved().dropFirst(count) where chapter.info.driveID != nil {
            directory.appendingPathComponent(chapter.key, isDirectory: true).removeItem()
        }
    }

    /// Remembers that the chapter was just opened.
    func touch(_ chapter: ChapterIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        setDate(Date(), in: folder(for: chapter))
    }

    func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Translation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func fileName(_ page: Int) -> String {
        String(format: "%04d.jpg", page)
    }

    static func key(for chapter: ChapterIdentifier) -> String {
        let text = [chapter.sourceKey, chapter.mangaKey, chapter.chapterKey].joined(separator: "\n")
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        return String(hash.prefix(32))
    }

    private func folder(for chapter: ChapterIdentifier) -> URL {
        directory.appendingPathComponent(Self.key(for: chapter), isDirectory: true)
    }

    private func readSaved() -> [Saved] {
        directory.contents.compactMap { folder -> Saved? in
            guard let info = readInfo(in: folder) else { return nil }
            let file = folder.appendingPathComponent("info.json")
            let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            return .init(
                key: folder.lastPathComponent,
                info: info,
                pages: folder.appendingPathComponent(info.folder, isDirectory: true),
                date: date ?? .distantPast
            )
        }
        .sorted { $0.date > $1.date }
    }

    private func setDate(_ date: Date, in folder: URL) {
        let file = folder.appendingPathComponent("info.json")
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private func readInfo(in folder: URL) -> Info? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")) else { return nil }
        return try? JSONDecoder().decode(Info.self, from: data)
    }

    private func write(_ info: Info, in folder: URL) throws {
        try JSONEncoder().encode(info).write(to: folder.appendingPathComponent("info.json"), options: .atomic)
    }
}
