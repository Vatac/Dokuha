//
//  TranslatorClient.swift
//  Aidoku
//
//  Fork: talks to the translator running on the user's own computer.
//

import Foundation

enum TranslatorError: LocalizedError, Equatable {
    case notSetUp
    case badAddress
    case unreachable
    case refused(status: Int, message: String)
    case unusablePage(Int)
    case failed(String)

    var errorDescription: String? {
        switch self {
            case .notSetUp: ForkL10n.string("TRANSLATOR_ERROR_NOT_SET_UP")
            case .badAddress: ForkL10n.string("TRANSLATOR_ERROR_ADDRESS")
            case .unreachable: ForkL10n.string("TRANSLATOR_ERROR_UNREACHABLE")
            case .refused(401, _): ForkL10n.string("TRANSLATOR_ERROR_CODE")
            case let .refused(_, message): message
            case let .unusablePage(number): ForkL10n.format("TRANSLATOR_ERROR_PAGE_FORMAT", number)
            case let .failed(message): message
        }
    }
}

struct TranslatorSettings {
    static let addressKey = "Translator.address"
    private static let codeAccount = "translator.code"
    private static let keychain = SyncKeychainStore(
        service: "\(Bundle.main.bundleIdentifier ?? "io.github.vatac.Dokuha").translator"
    )

    static var address: String {
        UserDefaults.standard.string(forKey: addressKey) ?? ""
    }

    static var code: String {
        ((try? keychain.readString(account: codeAccount)) ?? nil) ?? ""
    }

    static func save(address: String, code: String) throws {
        UserDefaults.standard.set(address.trimmingCharacters(in: .whitespacesAndNewlines), forKey: addressKey)
        try keychain.writeString(code.trimmingCharacters(in: .whitespacesAndNewlines), account: codeAccount)
    }

    /// Only Tailscale addresses are accepted. The code is sent over plain HTTP, which is safe inside
    /// Tailscale's encrypted tunnel and nowhere else.
    static func baseURL(from address: String) -> URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("http://") {
            text.removeFirst("http://".count)
        }
        while text.hasSuffix("/") {
            text.removeLast()
        }
        guard
            text.range(of: #"^[a-z0-9.-]+(:[0-9]{1,5})?$"#, options: .regularExpression) != nil,
            var components = URLComponents(string: "http://\(text)"),
            let host = components.host
        else {
            return nil
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { UInt8($0) }
        let isTailscaleIP = parts.count == 4 && numbers.count == 4 && numbers[0] == 100 && (64...127).contains(numbers[1])
        let isTailscaleName = host.hasSuffix(".ts.net") || (parts.count == 1 && host.first?.isLetter == true)
        guard isTailscaleIP || isTailscaleName else { return nil }
        components.port = components.port ?? 8377
        return components.url
    }
}

struct TranslatorClient: Sendable {
    struct Job: Decodable, Equatable, Sendable {
        enum State: String, Decodable, Sendable {
            case uploading, queued, working, done, failed
        }

        let id: String
        let state: State
        let message: String?
        let pages: Int
        let missing: Int?
        let have: [Int]
    }

    struct Chapter: Encodable, Sendable {
        let series: String
        let chapterKey: String
        let title: String
        let chapter: Double
        let pages: Int
        var again = false
        /// Later chapters to read first, by number.
        var ahead: [Double] = []
        /// "read" only reads the chapter, for a chapter before it.
        var kind: String?

        enum CodingKeys: String, CodingKey {
            case series
            case chapterKey = "chapter_key"
            case title, chapter, pages, again, ahead, kind
        }
    }

    private struct AheadRequest: Encodable {
        let series: String
        let title: String
        let chapters: [Double]
    }

    private struct AheadAnswer: Decodable {
        let need: [Double]
    }

    private struct InfoRequest: Encodable {
        let series: String
        let title: String
        let description: String
        let tags: [String]
    }

    private struct Health: Decodable {
        let app: String
    }

    private struct Failure: Decodable {
        let error: String
    }

    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: configuration)
    }()

    let baseURL: URL
    let code: String
    var session = Self.defaultSession

    static func configured() throws -> TranslatorClient {
        let address = TranslatorSettings.address
        let code = TranslatorSettings.code
        guard !address.isEmpty, !code.isEmpty else { throw TranslatorError.notSetUp }
        guard let baseURL = TranslatorSettings.baseURL(from: address) else { throw TranslatorError.badAddress }
        return .init(baseURL: baseURL, code: code)
    }

    func checkConnection() async throws {
        guard try await decode(Health.self, from: send("GET", "health")).app == "dokuha-translator" else {
            throw TranslatorError.unreachable
        }
    }

    func open(_ chapter: Chapter) async throws -> Job {
        try await decode(Job.self, from: send("POST", "jobs", body: JSONEncoder().encode(chapter)))
    }

    /// Which of these later chapters the computer has not read yet.
    func unread(_ chapters: [Double], series: String, title: String) async throws -> [Double] {
        let request = AheadRequest(series: series, title: title, chapters: chapters)
        return try await decode(AheadAnswer.self, from: send("POST", "ahead", body: JSONEncoder().encode(request))).need
    }

    func translateInfo(_ text: TitleTranslations.Text, series: String) async throws -> TitleTranslations.Text {
        let request = InfoRequest(series: series, title: text.title, description: text.description, tags: text.tags)
        let data = try await send("POST", "info", body: JSONEncoder().encode(request), timeout: 240)
        return try decode(TitleTranslations.Text.self, from: data)
    }

    func upload(_ data: Data, page: Int, job: String) async throws {
        _ = try await send("PUT", "jobs/\(job)/pages/\(page)", body: data)
    }

    func start(_ job: String) async throws -> Job {
        try await decode(Job.self, from: send("POST", "jobs/\(job)/start", body: Data()))
    }

    func status(_ job: String) async throws -> Job {
        try await decode(Job.self, from: send("GET", "jobs/\(job)"))
    }

    func page(_ page: Int, job: String) async throws -> Data {
        try await send("GET", "jobs/\(job)/pages/\(page)")
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw TranslatorError.unreachable // something else is answering at this address
        }
    }

    private func send(_ method: String, _ path: String, body: Data? = nil, timeout: TimeInterval = 20) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(code)", forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            if let body {
                (data, response) = try await session.upload(for: request, from: body)
            } else {
                (data, response) = try await session.data(for: request)
            }
        } catch let error as URLError where error.code != .cancelled {
            throw TranslatorError.unreachable
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error
            throw TranslatorError.refused(status: status, message: message ?? ForkL10n.string("TRANSLATOR_ERROR_UNREACHABLE"))
        }
        return data
    }
}
