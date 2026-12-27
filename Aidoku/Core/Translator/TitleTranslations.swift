//
//  TitleTranslations.swift
//  Aidoku
//
//  Fork: English titles, descriptions and genres for the manga page.
//

import AidokuRunner
import Combine
import Foundation

@MainActor
final class TitleTranslations: ObservableObject {
    static let shared = TitleTranslations(
        file: FileManager.default.applicationSupportDirectory.appendingPathComponent("TitleTranslations.json")
    )

    struct Text: Codable, Equatable, Sendable {
        var title: String
        var description: String
        var tags: [String]
    }

    struct Entry: Codable, Equatable {
        let original: Text
        let english: Text
        var showsOriginal = false
    }

    @Published private(set) var entries: [String: Entry]
    @Published private(set) var busy: Set<String> = []
    @Published var failure: String?

    private let file: URL
    private let makeClient: () throws -> TranslatorClient

    init(file: URL, makeClient: @escaping () throws -> TranslatorClient = TranslatorClient.configured) {
        self.file = file
        self.makeClient = makeClient
        let data = try? Data(contentsOf: file)
        entries = data.flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func entry(for manga: AidokuRunner.Manga) -> Entry? {
        entries[Self.key(manga)]
    }

    func isBusy(_ manga: AidokuRunner.Manga) -> Bool {
        busy.contains(Self.key(manga))
    }

    /// What the manga page should show. Text the user changed by hand is left alone.
    func shown(for manga: AidokuRunner.Manga) -> Text {
        let text = Self.text(of: manga)
        guard let entry = entry(for: manga), !entry.showsOriginal else { return text }
        return Self.replace(entry.original, with: entry.english, in: text)
    }

    /// The source's own word for a genre, which its search needs.
    func originalTag(_ tag: String, of manga: AidokuRunner.Manga) -> String {
        guard
            let entry = entry(for: manga),
            let index = entry.english.tags.firstIndex(of: tag),
            entry.original.tags.indices.contains(index)
        else {
            return tag
        }
        return entry.original.tags[index]
    }

    func translate(_ manga: AidokuRunner.Manga) async {
        let key = Self.key(manga)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }
        var original = Self.text(of: manga)
        if let entry = entries[key] {
            original = Self.replace(entry.english, with: entry.original, in: original)
        }
        do {
            let client = try makeClient()
            try await client.checkConnection()
            let english = try await client.translateInfo(original, series: "\(manga.sourceKey)\n\(manga.key)")
            remember(original: original, english: english, for: manga)
            await updateLibrary(manga)
        } catch TranslatorError.refused(404, _) {
            failure = ForkL10n.string("TRANSLATOR_ERROR_OLD_COMPUTER")
        } catch {
            failure = error.localizedDescription
        }
    }

    func remember(original: Text, english: Text, for manga: AidokuRunner.Manga) {
        entries[Self.key(manga)] = .init(original: original, english: english)
        save()
    }

    func setShowsOriginal(_ showsOriginal: Bool, for manga: AidokuRunner.Manga) async {
        entries[Self.key(manga)]?.showsOriginal = showsOriginal
        save()
        await updateLibrary(manga)
    }

    /// Library entries keep their own copy, so the library and its search show the same title.
    func updateLibrary(_ manga: AidokuRunner.Manga) async {
        guard let entry = entry(for: manga) else { return }
        let identifier = manga.identifier
        let isInLibrary = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            CoreDataManager.shared.hasLibraryManga(mangaId: identifier, context: context)
        }
        guard isInLibrary else { return }
        var snapshot = await MangaMetadataService.loadInitialState(for: manga).snapshot
        let old = Text(title: snapshot.title, description: snapshot.description ?? "", tags: snapshot.tags)
        let new = entry.showsOriginal
            ? Self.replace(entry.english, with: entry.original, in: old)
            : Self.replace(entry.original, with: entry.english, in: old)
        var fields: Set<MetadataEditableField> = []
        if new.title != old.title {
            snapshot.title = new.title
            fields.insert(.title)
        }
        if new.description != old.description {
            snapshot.description = new.description
            fields.insert(.description)
        }
        if new.tags != old.tags {
            snapshot.tags = new.tags
            fields.insert(.tags)
        }
        guard !fields.isEmpty else { return }
        do {
            _ = try await MangaMetadataService.save(.init(
                manga: manga,
                source: nil,
                snapshot: snapshot,
                editedFields: fields,
                resetFields: [],
                pendingCoverImage: nil
            ))
        } catch {
            failure = error.localizedDescription
        }
    }

    private func save() {
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }

    private static func key(_ manga: AidokuRunner.Manga) -> String {
        "\(manga.sourceKey)\n\(manga.key)"
    }

    private static func text(of manga: AidokuRunner.Manga) -> Text {
        .init(title: manga.title, description: manga.description ?? "", tags: manga.tags ?? [])
    }

    private static func replace(_ old: Text, with new: Text, in text: Text) -> Text {
        .init(
            title: text.title == old.title ? new.title : text.title,
            description: isSame(text.description, old.description) ? new.description : text.description,
            tags: text.tags == old.tags ? new.tags : text.tags
        )
    }

    // the library trims descriptions when it saves them
    private static func isSame(_ first: String, _ second: String) -> Bool {
        first.trimmingCharacters(in: .whitespacesAndNewlines) == second.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
