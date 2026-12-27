//
//  SnapshotPatch.swift
//  Aidoku
//
//  Fork: the difference between two library snapshots, so a sync only sends what changed.
//

import Foundation

/// Rebuilds a snapshot out of the pieces it shares with an older one and the pieces that are new.
struct SnapshotPatch: Codable, Equatable, Sendable {
    struct Piece: Codable, Equatable, Sendable {
        /// Pieces to copy from the older snapshot.
        var from: Int?
        var count: Int?
        /// New text.
        var text: String?
    }

    /// Higher than a full snapshot's, so versions of the app that can't read patches leave them alone.
    static let schemaVersion = 2

    private(set) var schemaVersion = Self.schemaVersion
    private(set) var pieces: [Piece] = []
    /// Checksum of the finished snapshot.
    let checksum: String
    /// How many library entries, chapters, history entries and so on are different.
    private(set) var items = 0

    init(from old: Data, to new: Data) {
        checksum = SyncEnvelopeCodec.sha256Hex(new)
        let oldParts = Self.split(old)
        let newParts = Self.split(new)
        var places: [UInt64: Int] = [:]
        for (index, part) in oldParts.enumerated() where part.count > 1 && places[Self.hash(old[part])] == nil {
            places[Self.hash(old[part])] = index
        }

        var isKept = [Bool](repeating: false, count: oldParts.count)
        var next = 0 // where the last copied piece ended
        var text = Data()
        var added = 0
        for (index, part) in newParts.enumerated() {
            let bytes = new[part]
            func matches(_ place: Int) -> Bool { oldParts.indices.contains(place) && old[oldParts[place]] == bytes }
            let place = matches(next) ? next : part.count > 1 ? places[Self.hash(bytes)] : nil
            guard let place, matches(place) else {
                text.append(bytes)
                added += Self.isItem(bytes, at: index) ? 1 : 0
                continue
            }
            if !text.isEmpty {
                pieces.append(.init(text: String(decoding: text, as: UTF8.self)))
                text = Data()
            }
            if place == next, let last = pieces.last, let from = last.from, let count = last.count, from + count == place {
                pieces[pieces.count - 1].count = count + 1
            } else {
                pieces.append(.init(from: place, count: 1))
            }
            isKept[place] = true
            next = place + 1
        }
        if !text.isEmpty {
            pieces.append(.init(text: String(decoding: text, as: UTF8.self)))
        }
        let removed = oldParts.indices.filter { !isKept[$0] && Self.isItem(old[oldParts[$0]], at: $0) }.count
        items = max(added, removed)
    }

    func apply(to old: Data) throws -> Data {
        let oldParts = Self.split(old)
        var new = Data()
        for piece in pieces {
            if let text = piece.text {
                new.append(contentsOf: text.utf8)
            } else if let from = piece.from, let count = piece.count, from >= 0, count > 0, count <= oldParts.count - from {
                new.append(old[oldParts[from].lowerBound..<oldParts[from + count - 1].upperBound])
            } else {
                throw SyncError.corruptedSnapshot("A change doesn't fit the snapshot before it.")
            }
        }
        let actual = SyncEnvelopeCodec.sha256Hex(new)
        guard actual == checksum else {
            throw SyncError.checksumMismatch(expected: checksum, actual: actual)
        }
        return new
    }

    static func items(in snapshot: Data) -> Int {
        split(snapshot).enumerated().filter { isItem(snapshot[$0.element], at: $0.offset) }.count
    }

    /// Cuts the JSON around the objects in its lists. Put back together, the parts are always the same bytes.
    private static func split(_ json: Data) -> [Range<Int>] {
        let open = UInt8(ascii: "{"), close = UInt8(ascii: "}"), comma = UInt8(ascii: ",")
        let openList = UInt8(ascii: "["), closeList = UInt8(ascii: "]")
        var parts: [Range<Int>] = []
        var start = 0
        json.withUnsafeBytes { bytes in
            for index in bytes.indices.dropLast() {
                let next = bytes[index + 1]
                let isEnd = switch bytes[index] {
                    case openList: next == open
                    case close: next == closeList || (next == comma && index + 2 < bytes.count && bytes[index + 2] == open)
                    case comma: next == open && index > 0 && bytes[index - 1] == close
                    default: false
                }
                if isEnd {
                    parts.append(start..<index + 1)
                    start = index + 1
                }
            }
        }
        if start < json.count {
            parts.append(start..<json.count)
        }
        return parts
    }

    private static func isItem(_ part: Data, at index: Int) -> Bool {
        index > 0 && part.first == UInt8(ascii: "{")
    }

    /// FNV-1a. `Data`'s own hash only looks at the first bytes, which are often the same here.
    private static func hash(_ data: Data) -> UInt64 {
        data.withUnsafeBytes { bytes in
            bytes.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        }
    }
}
