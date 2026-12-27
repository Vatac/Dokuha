//
//  ChapterDrive.swift
//  Aidoku
//
//  Fork: keeps translated chapters in the user's Google Drive, so every device can get them with the computer off.
//

import AidokuRunner
import Combine
import Foundation
import ZIPFoundation

@MainActor
final class ChapterDrive: ObservableObject {
    static let shared = ChapterDrive()

    static let savesChaptersKey = "GoogleDrive.savesChapters"
    static let freesSpaceKey = "GoogleDrive.freesSpace"
    /// How many saved chapters stay on the device when it frees up space.
    static let keptChapters = 10

    @Published private(set) var isUploading = false
    @Published private(set) var waiting = 0
    @Published private(set) var failure: String?

    private let client: GoogleDriveClient
    private let store: TranslationStore
    private let defaults: UserDefaults
    private let allowsNetwork: () -> Bool

    init(
        client: GoogleDriveClient = .shared,
        store: TranslationStore = .shared,
        defaults: UserDefaults = .standard,
        allowsNetwork: @escaping () -> Bool = ChapterDrive.followsWifiSetting
    ) {
        self.client = client
        self.store = store
        self.defaults = defaults
        self.allowsNetwork = allowsNetwork
    }

    nonisolated static func followsWifiSetting() -> Bool {
        !AppSettings.downloads.downloadOnlyOnWifi.get() || Reachability.getConnectionType() == .wifi
    }

    var isOn: Bool {
        client.auth.email != nil && isSet(Self.savesChaptersKey)
    }

    func refreshWaiting() {
        waiting = isOn ? store.saved().filter { $0.info.driveID == nil }.count : 0
    }

    /// Sends every chapter that isn't on Drive yet, one after the other.
    func uploadWaiting() async {
        refreshWaiting()
        guard isOn, !isUploading, allowsNetwork() else { return }
        isUploading = true
        failure = nil
        defer {
            isUploading = false
            refreshWaiting()
        }
        do {
            while isOn, let next = store.saved().first(where: { $0.info.driveID == nil }) {
                try await upload(next)
                refreshWaiting()
            }
            if isSet(Self.freesSpaceKey) {
                store.freeSpace(keeping: Self.keptChapters)
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Gets a chapter that was translated earlier, on this device or another one. False when there is none.
    func fetch(_ chapter: ChapterIdentifier, onFound: () -> Void = {}) async throws -> Bool {
        guard isOn else { return false }
        let key = TranslationStore.key(for: chapter)
        guard let file = try await client.files(["dokuha": "chapter", "chapter": key], limit: 5).first else { return false }
        onFound()
        let archive = try await client.download(file.id)
        let folder = try store.temporaryFolder()
        defer {
            archive.removeItem()
            folder.removeItem()
        }
        let count = try await Task.detached {
            try FileManager.default.unzipItem(at: archive, to: folder)
            return folder.contents.filter { $0.pathExtension == "jpg" }.count
        }.value
        guard
            count > 0,
            count == file.appProperties?["pages"].flatMap({ Int($0) }),
            (1...count).allSatisfy({ folder.appendingPathComponent(TranslationStore.fileName($0)).exists })
        else {
            throw GoogleDriveError.failed(ForkL10n.string("DRIVE_ERROR_DAMAGED"))
        }
        let missing = file.appProperties?["missing"].flatMap { Int($0) } ?? 0
        let name = file.name?.replacingOccurrences(of: ".cbz", with: "")
        try store.save(from: folder, pages: count, missing: missing, name: name, driveID: file.id, for: chapter)
        return true
    }

    func delete(_ chapter: ChapterIdentifier) async {
        guard client.auth.email != nil else { return }
        let files = (try? await client.files(["dokuha": "chapter", "chapter": TranslationStore.key(for: chapter)])) ?? []
        for file in files {
            try? await client.delete(file.id)
        }
    }

    private func upload(_ chapter: TranslationStore.Saved) async throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("Chapter-\(UUID().uuidString).cbz")
        defer { archive.removeItem() }
        let pages = chapter.pages
        try await Task.detached {
            // the pages are JPG already, so packing them tighter would only cost time
            try FileManager.default.zipItem(at: pages, to: archive, shouldKeepParent: false, compressionMethod: .none)
        }.value
        let file = try await client.upload(
            archive,
            name: "\(chapter.info.name ?? chapter.key).cbz",
            type: "application/vnd.comicbook+zip",
            labels: [
                "dokuha": "chapter",
                "chapter": chapter.key,
                "pages": "\(chapter.info.pages)",
                "missing": "\(chapter.info.missing)"
            ]
        )
        store.setDriveID(file.id, for: chapter)
        for old in try await client.files(["dokuha": "chapter", "chapter": chapter.key]) where old.id != file.id {
            try await client.delete(old.id)
        }
    }

    private func isSet(_ key: String) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }
}
