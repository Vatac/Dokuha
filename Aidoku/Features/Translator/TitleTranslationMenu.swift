//
//  TitleTranslationMenu.swift
//  Aidoku
//
//  Fork: translates the title, description and genres on the manga page.
//

import SwiftUI

struct TitleTranslationMenu: View {
    let viewModel: MangaView.ViewModel
    let translate: () -> Void

    @ObservedObject private var titles = TitleTranslations.shared

    var body: some View {
        Section {
            if titles.isBusy(viewModel.manga) {
                Button(ForkL10n.string("TRANSLATOR_PHASE_TRANSLATING")) {}
                    .disabled(true)
            } else if let entry = titles.entry(for: viewModel.manga) {
                Button {
                    Task {
                        await titles.setShowsOriginal(!entry.showsOriginal, for: viewModel.manga)
                    }
                } label: {
                    Label(
                        ForkL10n.string(entry.showsOriginal ? "TRANSLATOR_TITLE_ENGLISH" : "TRANSLATOR_TITLE_ORIGINAL"),
                        systemImage: "arrow.left.arrow.right"
                    )
                }
                Button(action: translate) {
                    Label(ForkL10n.string("TRANSLATOR_TITLE_AGAIN"), systemImage: "arrow.clockwise")
                }
            } else {
                Button(action: translate) {
                    Label(ForkL10n.string("TRANSLATOR_TITLE_TRANSLATE"), systemImage: "character.bubble")
                }
            }
        }
    }
}

/// Shows what went wrong when a title couldn't be translated.
struct TitleTranslationAlert: ViewModifier {
    @ObservedObject private var titles = TitleTranslations.shared

    func body(content: Content) -> some View {
        content.alert(
            ForkL10n.string("TRANSLATOR_TITLE"),
            isPresented: Binding(get: { titles.failure != nil }, set: { if !$0 { titles.failure = nil } })
        ) {
            Button(NSLocalizedString("OK"), role: .cancel) {}
        } message: {
            Text(titles.failure ?? "")
        }
    }
}
