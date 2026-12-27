//
//  SyncButton.swift
//  Aidoku
//
//  Fork: syncs from the library and manga pages, and shows how much goes up and down.
//

import Combine
import SwiftUI

@MainActor
enum SyncButton {
    /// Syncs and shows the counters. Opens the Google Drive settings when sync isn't set up yet.
    static func press(from controller: UIViewController?) {
        guard SyncEngine.shared.configuration.isEnabled else {
            let settings = NavigationView { GoogleDriveSettingsView().modifier(CloseButton()) }.navigationViewStyle(.stack)
            controller?.present(UIHostingController(rootView: settings), animated: true)
            return
        }
        SyncProgress.shared.handle(.started)
        SyncPill.show(in: controller?.view.window)
        Task {
            _ = try? await SyncEngine.shared.syncNow() // the counters show what went wrong
        }
    }

    /// Turns the button's arrows while anything syncs, also when it wasn't pressed.
    static func follow(_ item: UIBarButtonItem) -> AnyCancellable {
        SyncProgress.shared.$stage
            .map { $0 == .running }
            .removeDuplicates()
            .sink { [weak item] isRunning in
                guard let item else { return }
                item.accessibilityValue = isRunning ? ForkL10n.string("SYNC_STATUS_SYNCING") : nil
                if #available(iOS 18.0, *) {
                    if isRunning {
                        item.addSymbolEffect(.rotate, options: .repeating)
                    } else {
                        item.removeAllSymbolEffects()
                    }
                } else {
                    item.image = UIImage(systemName: isRunning ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath")
                }
            }
    }

    private struct CloseButton: ViewModifier {
        @Environment(\.dismiss) private var dismiss

        func body(content: Content) -> some View {
            content.toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("DONE")) { dismiss() }
                }
            }
        }
    }
}

struct SyncCounters: View {
    @ObservedObject var progress: SyncProgress = .shared

    var body: some View {
        HStack(spacing: 12) {
            counter("arrow.up", progress.up)
                .accessibilityLabel(ForkL10n.format("SYNC_COUNT_UP", progress.up.done, progress.up.total))
            counter("arrow.down", progress.down)
                .accessibilityLabel(ForkL10n.format("SYNC_COUNT_DOWN", progress.down.done, progress.down.total))
        }
    }

    private func counter(_ image: String, _ count: SyncProgress.Count) -> some View {
        HStack(spacing: 3) {
            Image(systemName: image)
                .imageScale(.small)
            Text(count.text)
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
    }
}

/// Floats above the tab bar while a sync that was asked for runs.
struct SyncPill: View {
    @ObservedObject var progress: SyncProgress = .shared

    private static var controller: UIHostingController<SyncPill>?
    private static var hiding: AnyCancellable?

    var body: some View {
        HStack(spacing: 10) {
            switch progress.stage {
                case .idle, .running:
                    ProgressView()
                    SyncCounters(progress: progress)
                case let .finished(action):
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(ForkL10n.string(action == .upToDate ? "SYNC_PILL_UP_TO_DATE" : "SYNC_PILL_DONE"))
                    if action != .upToDate {
                        SyncCounters(progress: progress)
                    }
                case let .failed(message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .lineLimit(3)
                        .minimumScaleFactor(0.8)
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.horizontal, 16)
        .animation(.default, value: progress.stage)
    }

    @MainActor
    static func show(in window: UIWindow?) {
        guard let window else { return }
        hide()
        let controller = UIHostingController(rootView: SyncPill())
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: window.trailingAnchor),
            controller.view.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -64),
            controller.view.heightAnchor.constraint(equalToConstant: 110)
        ])
        Self.controller = controller
        hiding = SyncProgress.shared.$stage
            .map { stage -> AnyPublisher<Void, Never> in
                switch stage {
                    case .idle, .running: Empty().eraseToAnyPublisher()
                    case .finished: Just(()).delay(for: 2.5, scheduler: DispatchQueue.main).eraseToAnyPublisher()
                    case .failed: Just(()).delay(for: 6, scheduler: DispatchQueue.main).eraseToAnyPublisher()
                }
            }
            .switchToLatest()
            .sink { _ in
                MainActor.assumeIsolated { hide() }
            }
    }

    @MainActor
    static func hide() {
        hiding = nil
        controller?.view.removeFromSuperview()
        controller = nil
    }
}
