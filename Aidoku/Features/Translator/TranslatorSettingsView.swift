//
//  TranslatorSettingsView.swift
//  Aidoku
//
//  Fork: where the user connects the app to the translator on their computer.
//

import SwiftUI

struct TranslatorSettingsView: View {
    private enum TestResult: Equatable {
        case connected
        case failed(String)
    }

    @State private var address = TranslatorSettings.address
    @State private var code = TranslatorSettings.code
    @AppStorage(ReadAhead.settingKey) private var readAhead = 5
    @State private var isTesting = false
    @State private var result: TestResult?
    @State private var storageSize: Int64 = 0
    @State private var showDeleteConfirm = false

    var body: some View {
        List {
            Section {
                TextField(ForkL10n.string("TRANSLATOR_ADDRESS"), text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(ForkL10n.string("TRANSLATOR_CODE"), text: $code)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                Button {
                    Task { await saveAndTest() }
                } label: {
                    HStack {
                        Text(ForkL10n.string("TRANSLATOR_SAVE_AND_TEST"))
                        Spacer()
                        if isTesting {
                            ProgressView()
                        }
                    }
                }
                .disabled(isTesting || address.isEmpty || code.isEmpty)
                switch result {
                    case .connected:
                        Label(ForkL10n.string("TRANSLATOR_CONNECTED"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case let .failed(message):
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    case nil:
                        EmptyView()
                }
            } header: {
                Text(ForkL10n.string("TRANSLATOR_COMPUTER"))
            } footer: {
                Text(ForkL10n.string("TRANSLATOR_SETUP_INFO"))
            }

            Section {
                Picker(ForkL10n.string("TRANSLATOR_READ_AHEAD"), selection: $readAhead) {
                    ForEach(ReadAhead.options, id: \.self) { count in
                        Text(count == 0 ? ForkL10n.string("TRANSLATOR_READ_AHEAD_OFF") : ForkL10n.format("TRANSLATOR_READ_AHEAD_COUNT", count))
                            .tag(count)
                    }
                }
            } footer: {
                Text(ForkL10n.string("TRANSLATOR_READ_AHEAD_INFO"))
            }

            Section {
                HStack {
                    Text(ForkL10n.string("TRANSLATOR_STORAGE"))
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: storageSize, countStyle: .file))
                        .foregroundStyle(.secondary)
                }
                Button(ForkL10n.string("TRANSLATOR_DELETE_ALL"), role: .destructive) {
                    showDeleteConfirm = true
                }
                .disabled(storageSize == 0)
                .confirmationDialog(
                    ForkL10n.string("TRANSLATOR_DELETE_ALL_CONFIRM"),
                    isPresented: $showDeleteConfirm,
                    titleVisibility: .visible
                ) {
                    Button(ForkL10n.string("TRANSLATOR_DELETE_ALL"), role: .destructive) {
                        TranslationStore.shared.deleteAll()
                        storageSize = 0
                    }
                }
            }
        }
        .navigationTitle(ForkL10n.string("TRANSLATOR_TITLE"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let directory = TranslationStore.shared.directory
            storageSize = await Task.detached {
                FileManager.default.folderSize(at: directory)
            }.value
        }
    }

    private func saveAndTest() async {
        isTesting = true
        result = nil
        do {
            try TranslatorSettings.save(address: address, code: code)
            try await TranslatorClient.configured().checkConnection()
            result = .connected
        } catch {
            result = .failed(error.localizedDescription)
        }
        isTesting = false
    }
}

/// The same page, opened from the reader the first time Translate is tapped.
struct TranslatorSetupSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PlatformNavigationStack {
            TranslatorSettingsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(NSLocalizedString("DONE")) {
                            dismiss()
                        }
                    }
                }
        }
    }
}
