//
//  GoogleDriveSettingsView.swift
//  Aidoku
//
//  Fork: connects the user's own Google Drive, for library sync and translated chapters.
//

import SwiftUI

struct GoogleDriveSettingsView: View {
    @AppStorage(GoogleDriveAuth.clientIDKey) private var clientID = ""
    @AppStorage(ChapterDrive.savesChaptersKey) private var savesChapters = true
    @AppStorage(ChapterDrive.freesSpaceKey) private var freesSpace = true
    @ObservedObject private var chapters = ChapterDrive.shared
    @State private var email = GoogleDriveAuth.shared.email
    @State private var syncsLibrary = SyncEngine.shared.usesGoogleDrive
    @State private var status: SyncStatusSnapshot?
    @State private var isBusy = false
    @State private var failure: String?
    @State private var page = GoogleSignInPage()

    private static let hasBuiltInClientID = GoogleDriveAuth.isClientID(
        Bundle.main.object(forInfoDictionaryKey: "GoogleDriveClientID") as? String ?? ""
    )

    var body: some View {
        List {
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
            if let email {
                accountSection(email)
                librarySection(email)
                chaptersSection
            } else {
                connectSection
            }
        }
        .navigationTitle(ForkL10n.string("DRIVE_TITLE"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .forkSyncStateChanged).receive(on: RunLoop.main)) { _ in
            Task { await refresh() }
        }
    }

    private var connectSection: some View {
        Section {
            if !Self.hasBuiltInClientID {
                TextField(ForkL10n.string("DRIVE_CLIENT_ID"), text: $clientID)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Button {
                Task { await connect() }
            } label: {
                HStack {
                    Text(ForkL10n.string("DRIVE_CONNECT"))
                    Spacer()
                    if isBusy {
                        ProgressView()
                    }
                }
            }
            .disabled(isBusy)
        } footer: {
            Text((Self.hasBuiltInClientID ? "" : ForkL10n.string("DRIVE_CLIENT_ID_INFO") + "\n\n") + ForkL10n.string("DRIVE_CONNECT_INFO"))
        }
    }

    private func accountSection(_ email: String) -> some View {
        Section {
            row("DRIVE_ACCOUNT", email)
            Button(ForkL10n.string("DRIVE_DISCONNECT"), role: .destructive) {
                Task { await disconnect() }
            }
            .disabled(isBusy)
        } footer: {
            Text(ForkL10n.string("DRIVE_DISCONNECT_INFO"))
        }
    }

    private func librarySection(_ email: String) -> some View {
        Section {
            Toggle(ForkL10n.string("DRIVE_SYNC_LIBRARY"), isOn: Binding(get: { syncsLibrary }, set: { isOn in
                syncsLibrary = isOn
                Task {
                    await SyncEngine.shared.setUsesGoogleDrive(isOn, account: email)
                    if isOn {
                        await sync()
                    }
                }
            }))
            .disabled(isBusy)
            if syncsLibrary {
                row("DRIVE_LAST_SYNCED", status?.lastSyncedAt?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                Button {
                    Task { await sync() }
                } label: {
                    HStack {
                        Text(ForkL10n.string("DRIVE_SYNC_NOW"))
                        Spacer()
                        if isBusy || status?.indicator == .syncing {
                            SyncCounters()
                                .foregroundStyle(.secondary)
                            ProgressView()
                        }
                    }
                }
                .disabled(isBusy)
            }
        } footer: {
            Text(ForkL10n.string("DRIVE_SYNC_LIBRARY_INFO"))
        }
    }

    private var chaptersSection: some View {
        Section {
            Toggle(ForkL10n.string("DRIVE_SAVE_CHAPTERS"), isOn: $savesChapters)
                .onChange(of: savesChapters) { _ in
                    Task { await chapters.uploadWaiting() }
                }
            if savesChapters {
                Toggle(ForkL10n.string("DRIVE_FREE_SPACE"), isOn: $freesSpace)
                if chapters.isUploading || chapters.waiting > 0 {
                    HStack {
                        Text(ForkL10n.string("DRIVE_WAITING"))
                        Spacer()
                        if chapters.isUploading {
                            ProgressView()
                        }
                        Text("\(chapters.waiting)")
                            .foregroundStyle(.secondary)
                    }
                }
                if let failure = chapters.failure {
                    Text(failure)
                        .foregroundStyle(.red)
                }
                if chapters.waiting > 0, !chapters.isUploading {
                    Button(ForkL10n.string("DRIVE_UPLOAD_NOW")) {
                        Task { await chapters.uploadWaiting() }
                    }
                }
            }
        } footer: {
            Text(ForkL10n.format("DRIVE_CHAPTERS_INFO", ChapterDrive.keptChapters))
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(ForkL10n.string(title))
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func refresh() async {
        email = GoogleDriveAuth.shared.email
        syncsLibrary = SyncEngine.shared.usesGoogleDrive
        status = await SyncEngine.shared.currentStatus()
        if syncsLibrary, let message = status?.lastErrorMessage {
            failure = message
        }
        chapters.refreshWaiting()
    }

    private func connect() async {
        isBusy = true
        failure = nil
        defer { isBusy = false }
        do {
            guard let clientID = GoogleDriveAuth.clientID else { throw GoogleDriveError.notSetUp }
            let request = GoogleDriveAuth.Request(clientID: clientID)
            let code = try await page.open(request)
            try await GoogleDriveAuth.shared.signIn(request, code: code)
            let account = try await GoogleDriveClient.shared.account()
            await GoogleDriveAuth.shared.setEmail(account)
            email = account
            Task { await chapters.uploadWaiting() }
        } catch GoogleDriveError.cancelled {
            // the user closed the page
        } catch {
            failure = error.localizedDescription
        }
    }

    private func disconnect() async {
        isBusy = true
        defer { isBusy = false }
        await SyncEngine.shared.setUsesGoogleDrive(false)
        await GoogleDriveAuth.shared.signOut()
        SnapshotCache.shared.clear()
        failure = nil
        await refresh()
    }

    private func sync() async {
        isBusy = true
        failure = nil
        defer { isBusy = false }
        do {
            try await SyncEngine.shared.syncNow()
        } catch {
            failure = error.localizedDescription
        }
        await refresh()
    }
}
