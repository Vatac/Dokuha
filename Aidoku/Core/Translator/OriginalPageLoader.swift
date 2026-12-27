//
//  OriginalPageLoader.swift
//  Aidoku
//
//  Fork: fetches a chapter's original pages as picture files, whatever kind of source they come from.
//

import AidokuRunner
import Foundation
import Nuke
import UIKit

struct OriginalPageLoader: Sendable {
    let source: AidokuRunner.Source?
    let manga: AidokuRunner.Manga
    let chapter: AidokuRunner.Chapter

    private let archives = ReaderTemporaryPageStore()

    init(source: AidokuRunner.Source?, manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) {
        self.source = source
        self.manga = manga
        self.chapter = chapter
    }

    func pages() async throws -> [Page] {
        let identifier = TranslationStore.identifier(manga: manga, chapter: chapter)
        let pages: [AidokuRunner.Page]
        if await DownloadManager.shared.isChapterDownloaded(chapter: identifier) {
            pages = await DownloadManager.shared.getDownloadedPages(for: identifier)
        } else if let source {
            pages = try await SourceExecutionCoordinator.shared.runForeground {
                try await source.getPageList(manga: manga, chapter: chapter)
            }
        } else {
            pages = []
        }
        let result = pages.map { $0.toOld(sourceId: manga.sourceKey, chapterId: chapter.key, language: nil) }
        guard !result.isEmpty else {
            throw TranslatorError.failed(ForkL10n.string("TRANSLATOR_ERROR_NO_PAGES"))
        }
        guard !result.contains(where: \.isTextPage) else {
            throw TranslatorError.failed(ForkL10n.string("TRANSLATOR_ERROR_TEXT_CHAPTER"))
        }
        return result
    }

    func data(for page: Page, number: Int) async throws -> Data {
        guard let data = try await original(page), let usable = Self.usable(data) else {
            throw TranslatorError.unusablePage(number)
        }
        return usable
    }

    func finish() async {
        await archives.removeAll()
    }

    /// The translator reads JPG, PNG and WebP. Anything else is converted.
    static func usable(_ data: Data) -> Data? {
        let isWebP = data.starts(with: Data("RIFF".utf8)) && data.dropFirst(8).starts(with: Data("WEBP".utf8))
        if data.starts(with: [0xFF, 0xD8, 0xFF]) || data.starts(with: [0x89, 0x50, 0x4E, 0x47]) || isWebP {
            return data
        }
        return UIImage(data: data)?.jpegData(compressionQuality: 0.95)
    }

    private func original(_ page: Page) async throws -> Data? {
        if let zipURL = page.zipURL.flatMap({ URL(string: $0) }), let path = page.imageURL {
            guard let file = await archives.storeArchiveEntry(from: zipURL, path: path) else { return nil }
            return try Data(contentsOf: file)
        } else if let url = page.imageURL.flatMap({ URL(string: $0) }) {
            return url.isFileURL ? try Data(contentsOf: url) : try await download(url, context: page.context)
        } else if let base64 = page.base64 {
            return Data(base64Encoded: base64)
        } else {
            return page.image?.jpegData(compressionQuality: 0.95)
        }
    }

    // the same steps a chapter download takes, see DownloadTask.downloadPage
    private func download(_ url: URL, context: PageContext?) async throws -> Data? {
        let urlRequest = if let source {
            await source.getModifiedImageRequest(url: url, context: context)
        } else {
            URLRequest(url: url)
        }
        let (data, response) = try await fetch(urlRequest)
        guard let source, source.features.processesPages else { return data }

        let container = ImageContainer(image: UIImage(data: data) ?? .mangaPlaceholder, data: data)
        let request = ImageRequest(urlRequest: urlRequest, userInfo: [.processesKey: true])
        let output = try await PageInterceptorProcessor(source: source, pageContext: context).processAsync(
            container,
            context: .init(
                request: request,
                response: .init(container: container, request: request, urlResponse: response),
                isCompleted: true
            )
        )
        guard let output else { return data }
        return output.image.jpegData(compressionQuality: 0.95)
    }

    private func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            let result = try? await URLSession.shared.data(for: request)
            if let result, (result.1 as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true {
                return result
            }
            guard attempt < 4 else {
                throw TranslatorError.failed(ForkL10n.string("TRANSLATOR_ERROR_SOURCE"))
            }
            try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
        }
    }
}
