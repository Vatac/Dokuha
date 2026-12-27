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
        case translating(String)
        case receiving(Int, Int)

        /// Short enough for the reader's title.
        var shortText: String {
            switch self {
                case .preparing: ForkL10n.string("TRANSLATOR_PHASE_PREPARING")
                case let .sending(done, total): ForkL10n.format("TRANSLATOR_PHASE_SENDING", done, total)
                case .translating: ForkL10n.string("TRANSLATOR_PHASE_TRANSLATING")
                case let .receiving(done, total): ForkL10n.format("TRANSLATOR_PHASE_RECEIVING", done, total)
            }
        }

        var detail: String {
            if case let .translating(message) = self, !message.isEmpty {
                return message
            }
            return shortText
        }
    }

    private static let pendingKey = "Translator.pending"
    private static let parallelTransfers = 3

    private let store: TranslationStore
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
        pollInterval: UInt64 = 3_000_000_000,
        makeClient: @escaping () throws -> TranslatorClient = TranslatorClient.configured
    ) {
        self.store = store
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
        again: Bool
    ) -> Task<Void, Never>? {
        let identifier = TranslationStore.identifier(manga: manga, chapter: chapter)
        return run(identifier) { [self] in
            let client = try makeClient()
            try await client.checkConnection()
            let loader = OriginalPageLoader(source: source, manga: manga, chapter: chapter)
            do {
                let job = try await send(loader, chapter: chapter, manga: manga, again: again, client: client, identifier: identifier)
                await loader.finish()
                pending[identifier] = job.id
                try await follow(job.id, client: client, identifier: identifier)
            } catch {
                await loader.finish()
                throw error
            }
        }
    }

    /// Picks up a chapter that was still being translated when the app closed.
    @discardableResult
    func resume(_ identifier: ChapterIdentifier) -> Task<Void, Never>? {
        guard let job = pending[identifier] else { return nil }
        return run(identifier, silentWhenUnreachable: true) { [self] in
            try await follow(job, client: makeClient(), identifier: identifier)
        }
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

    private func send(
        _ loader: OriginalPageLoader,
        chapter: AidokuRunner.Chapter,
        manga: AidokuRunner.Manga,
        again: Bool,
        client: TranslatorClient,
        identifier: ChapterIdentifier
    ) async throws -> TranslatorClient.Job {
        let pages = try await loader.pages()
        let number = Double(chapter.chapterNumber ?? chapter.volumeNumber ?? 1)
        let job = try await client.open(.init(
            series: "\(manga.sourceKey)\n\(manga.key)",
            chapterKey: chapter.key,
            title: manga.title,
            chapter: (max(number, 0) * 1000).rounded() / 1000,
            pages: pages.count,
            again: again
        ))
        guard job.state == .uploading || job.state == .failed else { return job }
        let have = Set(job.have)
        let todo = (1...pages.count).filter { !have.contains($0) }
        try await transfer(todo) { number in
            try await client.upload(loader.data(for: pages[number - 1], number: number), page: number, job: job.id)
        } progress: { done in
            self.set(.sending(have.count + done, pages.count), for: identifier)
        }
        return try await client.start(job.id)
    }

    private func follow(_ id: String, client: TranslatorClient, identifier: ChapterIdentifier) async throws {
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
                    try await receive(job, client: client, identifier: identifier)
                    return
                case .failed, .uploading:
                    let message = job.message.flatMap { $0.isEmpty ? nil : $0 }
                    throw TranslatorError.failed(message ?? ForkL10n.string("TRANSLATOR_ERROR_INTERRUPTED"))
            }
        }
    }

    private func receive(_ job: TranslatorClient.Job, client: TranslatorClient, identifier: ChapterIdentifier) async throws {
        let folder = try store.temporaryFolder()
        defer { folder.removeItem() }
        try await transfer(Array(1...max(job.pages, 1))) { number in
            let data = try await client.page(number, job: job.id)
            try data.write(to: folder.appendingPathComponent(TranslationStore.fileName(number)))
        } progress: { done in
            self.set(.receiving(done, job.pages), for: identifier)
        }
        try store.save(from: folder, pages: job.pages, missing: job.missing ?? 0, for: identifier)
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
