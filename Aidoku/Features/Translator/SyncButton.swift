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
        SyncProgress.shared.ask()
        SyncPill.show(in: controller?.view.window)
        Task {
            _ = try? await SyncEngine.shared.syncNow() // the counters show what went wrong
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

/// Its arrows turn while something is sent or received. Orange means there are changes that aren't on Google Drive yet,
/// and a red ! means the last sync didn't work.
final class SyncBarButton: UIBarButtonItem {
    private static let plainImage = UIImage(systemName: "arrow.triangle.2.circlepath")
    private static let failedImage = UIImage(systemName: "exclamationmark.arrow.triangle.2.circlepath")

    private var observers: Set<AnyCancellable> = []
    private var isTurning = false

    convenience init(action: @escaping () -> Void) {
        self.init(
            title: ForkL10n.string("DRIVE_SYNC_NOW"),
            image: Self.plainImage,
            primaryAction: UIAction { _ in action() }
        )
        title = ForkL10n.string("DRIVE_SYNC_NOW")
        image = Self.plainImage
        accessibilityIdentifier = "sync"
        SyncProgress.shared.$isBusy
            .removeDuplicates()
            .sink { [weak self] in self?.turn($0) }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: .forkSyncStateChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
        refresh()
    }

    private func refresh() {
        Task { [weak self] in
            let status = await SyncEngine.shared.currentStatus()
            self?.show(status.indicator)
        }
    }

    func show(_ indicator: SyncIndicator) {
        guard indicator != .syncing else { return } // the turning arrows show that
        image = indicator == .error ? Self.failedImage : Self.plainImage
        tintColor = indicator == .error ? .systemRed : indicator == .pendingChanges ? .systemOrange : nil
        accessibilityValue = switch indicator {
            case .error: ForkL10n.string("SYNC_STATUS_ERROR")
            case .pendingChanges: ForkL10n.string("SYNC_PILL_WAITING")
            default: nil
        }
    }

    private func turn(_ isOn: Bool) {
        guard isOn != isTurning else { return }
        isTurning = isOn
        guard #available(iOS 18.0, *) else { return }
        if isOn {
            addSymbolEffect(.rotate, options: .repeating)
        } else {
            removeAllSymbolEffects()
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
    static func show(in window: UIWindow?, progress: SyncProgress = .shared) {
        guard let window else { return }
        hide()
        let controller = UIHostingController(rootView: SyncPill(progress: progress))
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
        hiding = progress.$stage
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
