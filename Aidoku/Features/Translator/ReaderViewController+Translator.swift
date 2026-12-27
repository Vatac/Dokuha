//
//  ReaderViewController+Translator.swift
//  Aidoku
//
//  Fork: the Translate button in the reader.
//

import SwiftUI
import UIKit

extension ReaderViewController {
    private var translationIdentifier: ChapterIdentifier {
        TranslationStore.identifier(manga: manga, chapter: chapter)
    }

    var translationStatus: String? {
        TranslationManager.shared.phase(for: translationIdentifier)?.shortText
    }

    /// Tapping flips between English and Japanese once there is a translation, and holding opens the menu.
    /// Before that, tapping opens the menu.
    func makeTranslateButton() -> UIBarButtonItem {
        let info = TranslationManager.shared.phase(for: translationIdentifier) == nil
            ? TranslationStore.shared.info(for: translationIdentifier)
            : nil
        let showsEnglish = info?.showsOriginal == false
        let image = UIImage(systemName: showsEnglish ? "character.bubble.fill" : "character.bubble")
        let flip = info.map { info in
            UIAction(
                title: ForkL10n.string(info.showsOriginal ? "TRANSLATOR_SHOW_ENGLISH" : "TRANSLATOR_SHOW_ORIGINAL"),
                image: image
            ) { [weak self] _ in
                self?.flipTranslation()
            }
        }
        let button = UIBarButtonItem(
            title: flip == nil ? ForkL10n.string("TRANSLATOR_TITLE") : nil,
            image: flip == nil ? image : nil,
            primaryAction: flip,
            menu: UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    completion(self?.translateMenuItems() ?? [])
                }
            ])
        )
        button.accessibilityIdentifier = info.map { $0.showsOriginal ? "translate-original" : "translate-english" } ?? "translate-none"
        return button
    }

    func updateTranslateButton() {
        let new = makeTranslateButton()
        guard
            let index = navigationItem.rightBarButtonItems?.firstIndex(where: { $0.accessibilityIdentifier?.hasPrefix("translate-") == true }),
            navigationItem.rightBarButtonItems?[index].accessibilityIdentifier != new.accessibilityIdentifier
        else { return }
        navigationItem.rightBarButtonItems?[index] = new
    }

    func flipTranslation() {
        guard let info = TranslationStore.shared.info(for: translationIdentifier) else { return }
        TranslationStore.shared.setShowsOriginal(!info.showsOriginal, for: translationIdentifier)
        updateTranslateButton()
        reloadCurrentChapter()
    }

    func translateMenuItems() -> [UIMenuElement] {
        let identifier = translationIdentifier
        let store = TranslationStore.shared
        if let phase = TranslationManager.shared.phase(for: identifier) {
            return [UIAction(title: phase.detail, attributes: .disabled) { _ in }]
        }
        guard let info = store.info(for: identifier) else {
            return [
                UIAction(title: ForkL10n.string("TRANSLATOR_TRANSLATE"), image: UIImage(systemName: "character.bubble")) { [weak self] _ in
                    self?.translate(again: false)
                }
            ]
        }
        return [
            UIAction(
                title: ForkL10n.string(info.showsOriginal ? "TRANSLATOR_SHOW_ENGLISH" : "TRANSLATOR_SHOW_ORIGINAL"),
                image: UIImage(systemName: "arrow.left.arrow.right")
            ) { [weak self] _ in
                self?.flipTranslation()
            },
            UIAction(
                title: info.missing > 0
                    ? ForkL10n.format("TRANSLATOR_FILL_MISSING", info.missing)
                    : ForkL10n.string("TRANSLATOR_AGAIN"),
                image: UIImage(systemName: "arrow.clockwise")
            ) { [weak self] _ in
                self?.translate(again: true)
            },
            UIAction(
                title: ForkL10n.string("TRANSLATOR_DELETE"),
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { [weak self] _ in
                store.delete(identifier)
                Task { await ChapterDrive.shared.delete(identifier) }
                self?.updateTranslateButton()
                self?.reloadCurrentChapter()
            }
        ]
    }

    private func translate(again: Bool) {
        if AppSettings.general.incognitoMode.get() {
            showTranslatorMessage(ForkL10n.string("TRANSLATOR_ERROR_INCOGNITO"))
        } else if TranslatorSettings.address.isEmpty || TranslatorSettings.code.isEmpty {
            present(UIHostingController(rootView: TranslatorSetupSheet()), animated: true)
        } else {
            let chapter = chapter
            Task {
                let ahead = await chaptersAhead(limit: ReadAhead.limit)
                TranslationManager.shared.translate(source: source, manga: manga, chapter: chapter, ahead: ahead, again: again)
            }
        }
    }

    func observeTranslations() {
        addObserver(forName: .translationChanged) { [weak self] notification in
            guard let self, notification.object as? ChapterIdentifier == self.translationIdentifier else { return }
            self.loadNavbarTitle()
            if notification.userInfo?["finished"] as? Bool == true {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self.reloadCurrentChapter()
            } else if let error = notification.userInfo?["error"] as? String {
                self.showTranslatorMessage(error)
            }
        }
    }

    func resumeTranslation() {
        let identifier = translationIdentifier
        TranslationStore.shared.touch(identifier)
        TranslationManager.shared.resume(identifier, name: TranslationManager.name(manga: manga, chapter: chapter))
        if !AppSettings.general.incognitoMode.get(), ChapterDrive.followsWifiSetting() {
            TranslationManager.shared.fetchSaved(identifier)
        }
        Task { await ChapterDrive.shared.uploadWaiting() }
    }

    private func showTranslatorMessage(_ message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: ForkL10n.string("TRANSLATOR_TITLE"), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK"), style: .cancel))
        present(alert, animated: true)
    }
}
