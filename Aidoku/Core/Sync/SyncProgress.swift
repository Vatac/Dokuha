//
//  SyncProgress.swift
//  Aidoku
//
//  Fork: how much a sync is sending and getting.
//

import Combine
import Foundation

enum SyncProgressEvent: Equatable, Sendable {
    case started
    case sending(Int, Int)
    case getting(Int, Int)
    case finished(SyncAction)
    case failed(String)
}

@MainActor
final class SyncProgress: ObservableObject {
    static let shared = SyncProgress()

    struct Count: Equatable, Sendable {
        var done = 0
        var total = 0

        var text: String { "\(done)/\(total)" }
    }

    enum Stage: Equatable {
        case idle
        case running
        case finished(SyncAction)
        case failed(String)
    }

    @Published private(set) var stage = Stage.idle
    @Published private(set) var up = Count()
    @Published private(set) var down = Count()

    /// Can be called from anywhere. Events arrive in the order they were sent.
    nonisolated static func report(_ event: SyncProgressEvent) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { shared.handle(event) }
        }
    }

    func handle(_ event: SyncProgressEvent) {
        switch event {
            case .started:
                up = .init()
                down = .init()
                stage = .running
            case let .sending(done, total): up = .init(done: done, total: total)
            case let .getting(done, total): down = .init(done: done, total: total)
            case let .finished(action): stage = .finished(action)
            case let .failed(message): stage = .failed(message)
        }
    }
}
