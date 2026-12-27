//
//  ReadAhead.swift
//  Aidoku
//
//  Fork: picks the later chapters the translator reads first, so it knows where the story goes.
//

import AidokuRunner
import Foundation

enum ReadAhead {
    static let settingKey = "Translator.readAhead"
    static let options = [0, 1, 3, 5]

    static var limit: Int {
        UserDefaults.standard.object(forKey: settingKey) as? Int ?? 5
    }

    /// The number the computer files a chapter under.
    static func number(of chapter: AidokuRunner.Chapter) -> Double {
        let number = Double(chapter.chapterNumber ?? chapter.volumeNumber ?? 1)
        return (max(number, 0) * 1000).rounded() / 1000
    }

    /// The next chapters in story order, each number once, in the same language.
    static func chapters(
        after current: AidokuRunner.Chapter,
        in list: [AidokuRunner.Chapter],
        limit: Int,
        isReadable: (AidokuRunner.Chapter) -> Bool
    ) -> [AidokuRunner.Chapter] {
        guard limit > 0, current.chapterNumber != nil || current.volumeNumber != nil else { return [] }
        let now = number(of: current)
        let group = Set(current.scanlators ?? [])
        var found: [Double: AidokuRunner.Chapter] = [:]
        for chapter in list {
            let number = number(of: chapter)
            guard
                number > now,
                (chapter.chapterNumber == nil) == (current.chapterNumber == nil),
                chapter.language == current.language,
                isReadable(chapter)
            else {
                continue
            }
            // prefer the group that made the chapter being read
            if found[number] == nil || !group.isDisjoint(with: chapter.scanlators ?? []) {
                found[number] = chapter
            }
        }
        return found.sorted { $0.key < $1.key }.prefix(limit).map(\.value)
    }
}
