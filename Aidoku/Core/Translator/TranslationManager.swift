//
//  TranslationManager.swift
//  Aidoku
//
//  Fork: sends chapters to the translator, follows their progress, and saves the finished pages.
//

import AidokuRunner
import UIKit

extension Notification.Name {
    /// The object is the ChapterIdentifier. userInfo holds "finished" (Bool) or "error" (String) at the end.
    static let translationChanged = Self("Translator.translationChanged")
}

@MainActor
final class TranslationManager {
    static let shared = TranslationManager()

    enum Phase: Equatable {
        case preparing
        case sending(Int, Int)
        /// Sending later chapters for the computer to read first.
        case readingAhead(Int, Int)
        case translating(String)
        case receiving(Int, Int)
        /// Getting a chapter that was saved on Google Drive earlier.
        case fetching

        /// Short enough for the reader's title.
        var shortText: String {
            switch self {
                case .preparing: ForkL10n.string("TRANSLATOR_PHASE_PREPARING")
                case let .sending(done, total): ForkL10n.format("TRANSLATOR_PHASE_SENDING", done, total)
                case let .readingAhead(done, total): ForkL10n.format("TRANSLATOR_PHASE_AHEAD", done, total)
                case .translating: ForkL10n.string("TRANSLATOR_PHASE_TRANSLATING")
                case let .receiving(done, total): ForkL10n.format("TRANSLATOR_PHASE_RECEIVING", done, total)
                case .fetching: ForkL10n.string("TRANSLATOR_PHASE_FETCHING")
            }
        }

        var detail: String {
            if case let .translating(message) = self, !message.isEmpty {
                return message
            }
            if case let .readingAhead(done, total) = self {
                return ForkL10n.format("TRANSLATOR_PHASE_AHEAD_DETAIL", done, total)
            }
            return shortText
        }
    }

    private static let pendingKey = "Translator.pending"
    private static let parallelTransfers = 3

    private let store: TranslationStore
    private let drive: ChapterDrive
    private let makeClient: () throws -> TranslatorClient
    private let pollInterval: UInt64
    private var phases: [ChapterIdentifier: Phase] = [:]

    /// Chapters the computer is still working on, kept so they can be picked up after the app was closed.
    private var pending: [ChapterIdentifier: String] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: Self.pendingKey)
        }
    }

    init(
        store: TranslationStore = .shared,
        drive: ChapterDrive? = nil,
        pollInterval: UInt64 = 3_000_000_000,
        makeClient: @escaping () throws -> TranslatorClient = TranslatorClient.configured
    ) {
        self.store = store
        self.drive = drive ?? .shared
        self.pollInterval = pollInterval
        self.makeClient = makeClient
        let data = UserDefaults.standard.data(forKey: Self.pendingKey)
        pending = data.flatMap { try? JSONDecoder().decode([ChapterIdentifier: String].self, from: $0) } ?? [:]
    }

    func phase(for chapter: ChapterIdentifier) -> Phase? {
        phases[chapter]
    }

    @discardableResult
    func translate(
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        chapter: AidokuRunner.Chapter,
        ahead: [AidokuRunner.Chapter] = [],
        again: Bool
    ) -> Task<Void, Never>? {
        let identifier = TranslationStore.identifier(manga: manga, chapter: chapter)
        return run(identifier) { [self] in
            if !again, await fetch(identifier) {
                return
            }
            let client = try makeClient()
            try await client.checkConnection()
            let loader = OriginalPageLoader(source: source, manga: manga, chapter: chapter)
            do {
                var job = try await send(loader, ahead: ahead.map(ReadAhead.number), again: again, client: client) { done, total in
                    self.set(.sending(done, total), for: identifier)
                }
                if job.state == .uploading || job.state == .failed {
                    await sendAhead(ahead, source: source, manga: manga, client: client, identifier: identifier)
                    job = try await client.start(job.id)
                }
                await loader.finish()
                pending[identifier] = job.id
                try await follow(job.id, name: Self.name(manga: manga, chapter: chapter), client: client, identifier: identifier)
            } catch {
                await loader.finish()
                throw error
            }
        }
    }

    /// Picks up a chapter that was still being translated when the app closed.
    @discardableResult
    func resume(_ identifier: ChapterIdentifier, name: String? = nil) -> Task<Void, Never>? {
        guard let job = pending[identifier] else { return nil }
        return run(identifier, silentWhenUnreachable: true) { [self] in
            try await follow(job, name: name, client: makeClient(), identifier: identifier)
        }
    }

    /// Looks for an earlier translation on Google Drive when a chapter without one is opened.
    @discardableResult
    func fetchSaved(_ identifier: ChapterIdentifier) -> Task<Void, Never>? {
        guard phases[identifier] == nil, pending[identifier] == nil, store.info(for: identifier) == nil, drive.isOn else { return nil }
        return Task {
            let found = await fetch(identifier)
            if phases[identifier] == .fetching {
                phases[identifier] = nil
                NotificationCenter.default.post(name: .translationChanged, object: identifier, userInfo: ["finished": found])
            }
        }
    }

    // the computer can still translate the chapter when Drive can't be reached
    private func fetch(_ identifier: ChapterIdentifier) async -> Bool {
        let found = try? await drive.fetch(identifier) {
            self.set(.fetching, for: identifier)
        }
        return found ?? false
    }

    static func name(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) -> String {
        let number = ReadAhead.number(of: chapter)
        let text = number == number.rounded() ? "\(Int(number))" : "\(number)"
        return "\(manga.title.prefix(150)) - Ch \(text)"
    }

    private func run(
        _ identifier: ChapterIdentifier,
        silentWhenUnreachable: Bool = false,
        _ work: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never>? {
        guard phases[identifier] == nil else { return nil }
        set(.preparing, for: identifier)

        let backgroundTime = BackgroundTime()
        return Task {
            var result: [String: Any]?
            do {
                try await work()
                pending[identifier] = nil
                result = ["finished": true]
                Task { await drive.uploadWaiting() }
            } catch {
                let unreachable = error as? TranslatorError == .unreachable
                if !unreachable {
                    pending[identifier] = nil
                }
                if !(unreachable && silentWhenUnreachable) {
                    result = ["error": error.localizedDescription]
                }
            }
            phases[identifier] = nil
            NotificationCenter.default.post(name: .translationChanged, object: identifier, userInfo: result)
            backgroundTime.end()
        }
    }

    private func set(_ phase: Phase, for identifier: ChapterIdentifier) {
        guard phases[identifier] != phase else { return }
        phases[identifier] = phase
        NotificationCenter.default.post(name: .translationChanged, object: identifier)
    }

    /// Opens a job and sends the pages the computer doesn't have yet. It still has to be started.
    private func send(
        _ loader: OriginalPageLoader,
        ahead: [Double] = [],
        again: Bool = false,
        onlyRead: Bool = false,
        client: TranslatorClient,
        progress: (Int, Int) -> Void = { _, _ in }
    ) async throws -> TranslatorClient.Job {
        let pages = try await loader.pages()
        let job = try await client.open(.init(
            series: "\(loader.manga.sourceKey)\n\(loader.manga.key)",
            chapterKey: loader.chapter.key,
            title: loader.manga.title,
            chapter: ReadAhead.number(of: loader.chapter),
            pages: pages.count,
            again: again,
            ahead: ahead,
            kind: onlyRead ? "read" : nil
        ))
        guard job.state == .uploading || job.state == .failed else { return job }
        let have = Set(job.have)
        let todo = (1...pages.count).filter { !have.contains($0) }
        try await transfer(todo) { number in
            try await client.upload(loader.data(for: pages[number - 1], number: number), page: number, job: job.id)
        } progress: { done in
            progress(have.count + done, pages.count)
        }
        return job
    }

    /// Sends later chapters for the computer to read first. This only makes the translation better,
    /// so a chapter that can't be sent is skipped.
    private func sendAhead(
        _ chapters: [AidokuRunner.Chapter],
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        client: TranslatorClient,
        identifier: ChapterIdentifier
    ) async {
        guard !chapters.isEmpty else { return }
        let need = try? await client.unread(
            chapters.map(ReadAhead.number),
            series: "\(manga.sourceKey)\n\(manga.key)",
            title: manga.title
        )
        guard let need else { return }
        let todo = chapters.filter { need.contains(ReadAhead.number(of: $0)) }
        for (index, chapter) in todo.enumerated() {
            set(.readingAhead(index + 1, todo.count), for: identifier)
            let loader = OriginalPageLoader(source: source, manga: manga, chapter: chapter)
            if let job = try? await send(loader, onlyRead: true, client: client), job.state == .uploading || job.state == .failed {
                _ = try? await client.start(job.id)
            }
            await loader.finish()
        }
    }

    private func follow(_ id: String, name: String?, client: TranslatorClient, identifier: ChapterIdentifier) async throws {
        var misses = 0
        while true {
            let job: TranslatorClient.Job
            do {
                job = try await client.status(id)
                misses = 0
            } catch TranslatorError.unreachable where misses < 5 {
                // normal right after the app comes back from the background
                misses += 1
                try await Task.sleep(nanoseconds: pollInterval)
                continue
            }
            switch job.state {
                case .queued, .working:
                    set(.translating(job.message ?? ""), for: identifier)
                    try await Task.sleep(nanoseconds: pollInterval)
                case .done:
                    try await receive(job, name: name, client: client, identifier: identifier)
                    return
                case .failed, .uploading:
                    let message = job.message.flatMap { $0.isEmpty ? nil : $0 }
                    throw TranslatorError.failed(message ?? ForkL10n.string("TRANSLATOR_ERROR_INTERRUPTED"))
            }
        }
    }

    private func receive(
        _ job: TranslatorClient.Job,
        name: String?,
        client: TranslatorClient,
        identifier: ChapterIdentifier
    ) async throws {
        let folder = try store.temporaryFolder()
        defer { folder.removeItem() }
        try await transfer(Array(1...max(job.pages, 1))) { number in
            let data = try await client.page(number, job: job.id)
            try data.write(to: folder.appendingPathComponent(TranslationStore.fileName(number)))
        } progress: { done in
            self.set(.receiving(done, job.pages), for: identifier)
        }
        try store.save(from: folder, pages: job.pages, missing: job.missing ?? 0, name: name, for: identifier)
    }

    /// Handles a few pages at a time, so a whole chapter is never held in memory.
    private func transfer(
        _ numbers: [Int],
        _ work: @escaping @Sendable (Int) async throws -> Void,
        progress: (Int) -> Void
    ) async throws {
        progress(0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var waiting = numbers.makeIterator()
            for _ in 0..<Self.parallelTransfers {
                guard let number = waiting.next() else { break }
                group.addTask { try await work(number) }
            }
            var done = 0
            while try await group.next() != nil {
                done += 1
                progress(done)
                if let number = waiting.next() {
                    group.addTask { try await work(number) }
                }
            }
        }
    }
}

/// Asks iOS for a little extra time to finish sending when the user leaves the app.
@MainActor
private final class BackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
