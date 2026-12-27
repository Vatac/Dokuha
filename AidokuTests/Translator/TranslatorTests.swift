//
//  TranslatorTests.swift
//  AidokuTests
//

@testable import Aidoku
import AidokuRunner
import Foundation
import SwiftUI
import Testing
import UIKit

private final class LocalPagesRunner: AidokuRunner.Runner {
    let features: AidokuRunner.SourceFeatures = .init()
    private let pages: [URL]

    init(pages: [URL]) {
        self.pages = pages
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        .init(entries: [], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        manga
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        pages.map { AidokuRunner.Page(content: .url(url: $0, context: nil)) }
    }
}

/// Answers like the translator on the computer does.
private final class FakeComputer: URLProtocol {
    nonisolated(unsafe) static var requests: [String] = []
    nonisolated(unsafe) static var polls = 0
    nonisolated(unsafe) static var failure: String?
    nonisolated(unsafe) static var english = Data()
    private static let lock = NSLock()

    static func reset(english: Data) {
        requests = []
        polls = 0
        failure = nil
        self.english = english
    }

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeComputer.self]
        return URLSession(configuration: configuration)
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let (status, data) = Self.lock.withLock { answer() }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func answer() -> (Int, Data) {
        let line = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
        Self.requests.append(line)
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer GOOD" else {
            return (401, Data(#"{"error": "The code is wrong."}"#.utf8))
        }
        func job(_ state: String, _ message: String = "", have: String = "[]") -> (Int, Data) {
            (200, Data(#"{"id": "abc", "state": "\#(state)", "message": "\#(message)", "pages": 3, "missing": 2, "have": \#(have)}"#.utf8))
        }
        switch line {
            case "GET /health": return (200, Data(#"{"app": "dokuha-translator", "version": 1, "engine": "claude"}"#.utf8))
            case "POST /jobs": return job("uploading", have: "[1]")
            case "POST /jobs/abc/start": return job("queued", "Starting")
            case "GET /jobs/abc":
                Self.polls += 1
                if let failure = Self.failure {
                    return job("failed", failure)
                }
                return Self.polls < 3 ? job("working", "Translating pages 1 to 3") : job("done")
            default:
                return line.hasPrefix("GET /jobs/abc/pages/") ? (200, Self.english) : (200, Data("{}".utf8))
        }
    }
}

@MainActor
@Suite(.serialized)
struct TranslatorTests {
    private struct Setup {
        let source: AidokuRunner.Source
        let manga: AidokuRunner.Manga
        let chapter: AidokuRunner.Chapter
        let identifier: ChapterIdentifier
        let folder: URL
    }

    private static func picture(_ text: String, color: UIColor) -> Data {
        let size = CGSize(width: 800, height: 1150)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            color.setFill()
            context.fill(CGRect(x: 60, y: 300, width: 680, height: 500))
            (text as NSString).draw(at: CGPoint(x: 120, y: 480), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 110),
                .foregroundColor: UIColor.white
            ])
        }.pngData()!
    }

    private func makeSetup() throws -> Setup {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TranslatorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pages = try (1...3).map { number in
            let url = folder.appendingPathComponent("\(number).png")
            try Self.picture("日本語 \(number)", color: .systemIndigo).write(to: url)
            return url
        }
        let source = AidokuRunner.Source(
            key: "translator-test",
            name: "Translator Test",
            version: 1,
            contentRating: .safe,
            runner: LocalPagesRunner(pages: pages)
        )
        let chapter = AidokuRunner.Chapter(key: "ch-12", title: "Chapter 12", chapterNumber: 12, volumeNumber: 2)
        let manga = AidokuRunner.Manga(sourceKey: source.key, key: UUID().uuidString, title: "Test Series", chapters: [chapter])
        return .init(
            source: source,
            manga: manga,
            chapter: chapter,
            identifier: TranslationStore.identifier(manga: manga, chapter: chapter),
            folder: folder
        )
    }

    private func makeManager(code: String = "GOOD") -> TranslationManager {
        .init(pollInterval: 10_000_000) {
            .init(baseURL: URL(string: "http://100.100.1.2:8377")!, code: code, session: FakeComputer.session)
        }
    }

    @Test func onlyTailscaleAddressesAreAccepted() {
        #expect(TranslatorSettings.baseURL(from: " 100.100.1.2 ")?.absoluteString == "http://100.100.1.2:8377")
        #expect(TranslatorSettings.baseURL(from: "http://100.64.0.1:9000/")?.absoluteString == "http://100.64.0.1:9000")
        #expect(TranslatorSettings.baseURL(from: "My-PC.tail1234.ts.net")?.absoluteString == "http://my-pc.tail1234.ts.net:8377")
        #expect(TranslatorSettings.baseURL(from: "my-pc")?.absoluteString == "http://my-pc:8377")
        for bad in [
            "", "8.8.8.8", "100.200.1.2", "100.63.1.2", "192.168.1.5", "example.com", "https://100.100.1.2",
            "100.100.1.2@evil.com", "100.100.1.2/x", "1681915904", "0x5db8d822", "ts.net.evil.com", "100.100.1.2:99999999"
        ] {
            #expect(TranslatorSettings.baseURL(from: bad) == nil, "\(bad)")
        }
    }

    @Test func translatesAWholeChapterAndSwitchesBack() async throws {
        let setup = try makeSetup()
        defer { TranslationStore.shared.delete(setup.identifier) }
        let english = Self.picture("English", color: .systemGreen)
        FakeComputer.reset(english: english)
        let viewModel = ReaderPagedViewModel(source: setup.source, manga: setup.manga)
        await viewModel.loadPages(chapter: setup.chapter)
        #expect(viewModel.pages.map { URL(string: $0.imageURL ?? "")?.lastPathComponent } == ["1.png", "2.png", "3.png"])

        let manager = makeManager()
        let task = manager.translate(source: setup.source, manga: setup.manga, chapter: setup.chapter, again: false)
        #expect(manager.translate(source: setup.source, manga: setup.manga, chapter: setup.chapter, again: false) == nil)
        await task?.value

        // page 1 was already on the computer, so only 2 and 3 are sent
        #expect(FakeComputer.requests.filter { $0.hasPrefix("PUT") }.sorted() == ["PUT /jobs/abc/pages/2", "PUT /jobs/abc/pages/3"])
        #expect(manager.phase(for: setup.identifier) == nil)
        #expect(manager.resume(setup.identifier) == nil)
        #expect(TranslationStore.shared.info(for: setup.identifier)?.missing == 2)

        await viewModel.loadPages(chapter: setup.chapter)
        let shown = viewModel.pages.compactMap { $0.imageURL.flatMap { URL(string: $0) } }
        #expect(shown.count == 3)
        #expect(try shown.allSatisfy { try Data(contentsOf: $0) == english })

        for _ in 0..<2 {
            TranslationStore.shared.setShowsOriginal(true, for: setup.identifier)
            await viewModel.loadPages(chapter: setup.chapter)
            #expect(viewModel.pages.first?.imageURL?.hasSuffix("1.png") == true)
            TranslationStore.shared.setShowsOriginal(false, for: setup.identifier)
            await viewModel.preload(chapter: setup.chapter)
            await viewModel.loadPages(chapter: setup.chapter)
            #expect(viewModel.pages.first?.imageURL?.hasSuffix("0001.jpg") == true)
        }
    }

    @Test func explainsFailures() async throws {
        let setup = try makeSetup()
        FakeComputer.reset(english: Data())
        FakeComputer.failure = "Your AI plan has hit its limit for now."
        var messages: [String] = []
        let token = NotificationCenter.default.addObserver(forName: .translationChanged, object: nil, queue: nil) { notification in
            if let message = notification.userInfo?["error"] as? String {
                messages.append(message)
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        await makeManager().translate(source: setup.source, manga: setup.manga, chapter: setup.chapter, again: false)?.value
        await makeManager(code: "BAD").translate(source: setup.source, manga: setup.manga, chapter: setup.chapter, again: false)?.value
        #expect(messages == ["Your AI plan has hit its limit for now.", ForkL10n.string("TRANSLATOR_ERROR_CODE")])
        #expect(TranslationStore.shared.pages(for: setup.identifier) == nil)
    }

    /// Saves pictures of the real screens when the check workflow asks for them.
    @Test func screenshots() async throws {
        let setup = try makeSetup()
        defer { TranslationStore.shared.delete(setup.identifier) }
        FakeComputer.reset(english: Self.picture("English", color: .systemGreen))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        defer { window.isHidden = true }

        func show(_ controller: UIViewController) async throws {
            window.rootViewController = controller
            window.makeKeyAndVisible()
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        func save(_ name: String) throws {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let folder = URL(fileURLWithPath: "/tmp/translator-screenshots", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try image.pngData()?.write(to: folder.appendingPathComponent("\(name).png"))
        }

        try await show(UIHostingController(rootView: TranslatorSetupSheet()))
        try save("settings")

        let reader = ReaderViewController(source: setup.source, manga: setup.manga, chapter: setup.chapter)
        try await show(UINavigationController(rootViewController: reader))
        try await Task.sleep(nanoseconds: 6_000_000_000)
        try save("reader-original")
        #expect(reader.navigationItem.rightBarButtonItems?.count == 3)
        #expect(reader.translateMenuItems().count == 1)

        await makeManager().translate(source: setup.source, manga: setup.manga, chapter: setup.chapter, again: false)?.value
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try save("reader-english")
        #expect(reader.translateMenuItems().count == 3)

        reader.navigationItem.setTitle(upper: TranslationManager.Phase.sending(112, 171).shortText, lower: "Chapter 12")
        try await Task.sleep(nanoseconds: 500_000_000)
        try save("reader-sending")
    }
}
