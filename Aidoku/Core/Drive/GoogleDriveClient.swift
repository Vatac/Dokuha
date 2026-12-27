//
//  GoogleDriveClient.swift
//  Aidoku
//
//  Fork: the few Google Drive requests the app needs. Everything goes in one folder named "Dokuha TL".
//

import Foundation

struct GoogleDriveClient: Sendable {
    static let shared = GoogleDriveClient(auth: .shared)

    struct File: Decodable, Equatable, Sendable {
        let id: String
        let name: String?
        let size: String?
        let createdTime: String?
        let appProperties: [String: String]?

        var created: Date {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return createdTime.flatMap(formatter.date) ?? .distantPast
        }
    }

    private struct FileList: Decodable {
        let files: [File]
    }

    private struct NewFile: Encodable {
        let name: String
        var mimeType: String?
        var parents: [String]?
        let appProperties: [String: String]
    }

    private struct About: Decodable {
        struct User: Decodable {
            let emailAddress: String?
            let displayName: String?
        }

        let user: User
    }

    private struct Failure: Decodable {
        struct Detail: Decodable {
            struct Reason: Decodable {
                let reason: String?
            }

            let message: String?
            let errors: [Reason]?
        }

        let error: Detail
    }

    private static let api = "https://www.googleapis.com/drive/v3"
    private static let fields = "id,name,size,createdTime,appProperties"
    private static let folderType = "application/vnd.google-apps.folder"

    let auth: GoogleDriveAuth
    var session = URLSessionSyncHTTPClient.makeDefaultSession()
    var retryDelay: UInt64 = 1_000_000_000

    func account() async throws -> String {
        let data = try await send(url("/about", ["fields": "user"]))
        let user = try JSONDecoder().decode(About.self, from: data).user
        return user.emailAddress ?? user.displayName ?? "Google"
    }

    /// Sends something small in one go. `progress` gets a number from 0 to 1.
    func upload(
        _ content: Data,
        name: String,
        type: String,
        labels: [String: String],
        folder: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> File {
        let boundary = "Dokuha-\(UUID().uuidString)"
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body.append(try JSONEncoder().encode(NewFile(name: name, mimeType: type, parents: [folder], appProperties: labels)))
        body.append(contentsOf: "\r\n--\(boundary)\r\nContent-Type: \(type)\r\n\r\n".utf8)
        body.append(content)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var request = URLRequest(url: url("/files", ["uploadType": "multipart", "fields": Self.fields], upload: true))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, _) = try await perform(request) { [body] request in
            try await session.upload(for: request, from: body, delegate: TransferWatcher(progress))
        }
        return try JSONDecoder().decode(File.self, from: data)
    }

    /// Files whose labels all match, newest first.
    func files(_ labels: [String: String], limit: Int = 100) async throws -> [File] {
        let query = labels.sorted { $0.key < $1.key }
            .map { "appProperties has { key='\($0.key)' and value='\($0.value)' }" }
            + ["trashed = false"]
        let data = try await send(url("/files", [
            "q": query.joined(separator: " and "),
            "orderBy": "createdTime desc",
            "pageSize": "\(limit)",
            "spaces": "drive",
            "fields": "files(\(Self.fields))"
        ]))
        return try JSONDecoder().decode(FileList.self, from: data).files
    }

    func upload(_ file: URL, name: String, type: String, labels: [String: String]) async throws -> File {
        let new = try await NewFile(name: name, mimeType: type, parents: [folder()], appProperties: labels)
        var start = URLRequest(url: url("/files", ["uploadType": "resumable", "fields": Self.fields], upload: true))
        start.httpMethod = "POST"
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue(type, forHTTPHeaderField: "X-Upload-Content-Type")
        start.httpBody = try JSONEncoder().encode(new)
        let (_, response) = try await perform(start) { try await session.data(for: $0) }
        guard
            let location = response.value(forHTTPHeaderField: "Location").flatMap({ URL(string: $0) }),
            location.scheme == "https",
            location.host?.hasSuffix(".googleapis.com") == true
        else {
            throw GoogleDriveError.failed("no upload address")
        }
        var put = URLRequest(url: location)
        put.httpMethod = "PUT"
        put.timeoutInterval = 300
        put.setValue(type, forHTTPHeaderField: "Content-Type")
        let (data, _) = try await perform(put) { try await session.upload(for: $0, fromFile: file) }
        return try JSONDecoder().decode(File.self, from: data)
    }

    /// Saves to a temporary file, which the caller removes.
    func download(_ id: String, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        var request = URLRequest(url: url("/files/\(id)", ["alt": "media"]))
        request.timeoutInterval = 300
        let (saved, _) = try await perform(request) { request in
            let (file, response) = try await session.download(for: request, delegate: TransferWatcher(progress))
            guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true else {
                return try (Data(contentsOf: file), response) // Google's reason
            }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("Drive-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: file, to: target)
            return (Data(target.path.utf8), response)
        }
        return URL(fileURLWithPath: String(data: saved, encoding: .utf8) ?? "")
    }

    func delete(_ id: String) async throws {
        var request = URLRequest(url: url("/files/\(id)", [:]))
        request.httpMethod = "DELETE"
        _ = try await perform(request, isGone: true) { try await session.data(for: $0) }
    }

    func folder() async throws -> String {
        if let folder = try await files(["dokuha": "folder"], limit: 1).first {
            return folder.id
        }
        var request = URLRequest(url: url("/files", ["fields": Self.fields]))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            NewFile(name: "Dokuha TL", mimeType: Self.folderType, appProperties: ["dokuha": "folder"])
        )
        let (data, _) = try await perform(request) { try await session.data(for: $0) }
        return try JSONDecoder().decode(File.self, from: data).id
    }

    private func url(_ path: String, _ query: [String: String], upload: Bool = false) -> URL {
        let base = upload ? Self.api.replacingOccurrences(of: "/drive/", with: "/upload/drive/") : Self.api
        var components = URLComponents(string: base + path)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { .init(name: $0.key, value: $0.value) }
        }
        return components.url!
    }

    private func send(_ url: URL) async throws -> Data {
        try await perform(URLRequest(url: url)) { try await session.data(for: $0) }.0
    }

    /// Adds the sign-in, and tries again when Google is busy or the sign-in ran out.
    private func perform(
        _ request: URLRequest,
        isGone: Bool = false,
        _ work: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            var request = request
            let token = try await auth.accessToken()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await work(request)
            } catch let error as URLError where error.code != .cancelled {
                throw GoogleDriveError.offline
            }
            guard let response = response as? HTTPURLResponse else { throw GoogleDriveError.offline }
            if (200..<300).contains(response.statusCode) || (isGone && response.statusCode == 404) {
                return (data, response)
            }
            let failure = try? JSONDecoder().decode(Failure.self, from: data).error
            let reason = failure?.errors?.first?.reason ?? ""
            let isBusy = response.statusCode == 429 || response.statusCode >= 500 || reason.hasSuffix("ateLimitExceeded")
            if attempt < 4, isBusy || (response.statusCode == 401 && attempt == 1) {
                if response.statusCode == 401 {
                    await auth.forgetAccessToken()
                } else {
                    try await Task.sleep(nanoseconds: retryDelay << UInt64(attempt - 1))
                }
                continue
            }
            switch (response.statusCode, reason) {
                case (401, _): throw GoogleDriveError.signedOut
                case (_, "storageQuotaExceeded"): throw GoogleDriveError.full
                case (_, "accessNotConfigured"): throw GoogleDriveError.apiOff
                default: throw GoogleDriveError.failed(failure?.message ?? "\(response.statusCode)")
            }
        }
    }
}

/// Follows one upload or download.
private final class TransferWatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let progress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        guard task is URLSessionDownloadTask else { return }
        observation = task.progress.observe(\.fractionCompleted) { [progress] value, _ in
            progress(value.fractionCompleted)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        progress(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}
