//
//  KSearchEngine.swift
//
//  Ganpi - macOS Text Editor
//
//  Created by KARINO Masatsugu for Ganpi Project on 2026/03/12,
//  with architectural assistance by Sebastian, his loyal AI butler.
//  All rights reserved.
//


import Foundation

enum KSearchEngineError: Error {
    case emptySearchString
    case invalidRange
}

struct KSearchEntry {
    let searchString: String
    let replaceString: String?
    let useRegex: Bool
    let ignoreCase: Bool
}

final class KSearchEngine {
    
    let entry: KSearchEntry
    
    private let _regex: NSRegularExpression
    private let _replacementTemplate: String
    
    init(entry: KSearchEntry) throws {
        guard !entry.searchString.isEmpty else {
            throw KSearchEngineError.emptySearchString
        }
        
        self.entry = entry
        
        let pattern = entry.useRegex
            ? entry.searchString
            : NSRegularExpression.escapedPattern(for: entry.searchString)
        
        var options: NSRegularExpression.Options = [.anchorsMatchLines]
        if entry.ignoreCase {
            options.insert(.caseInsensitive)
        }
        
        _regex = try NSRegularExpression(pattern: pattern, options: options)
        
        if let replaceString = entry.replaceString {
            _replacementTemplate = entry.useRegex
                ? replaceString
                : NSRegularExpression.escapedTemplate(for: replaceString)
        } else {
            _replacementTemplate = ""
        }
    }
    
    // ストレージの書記素座標で受け取り、FoundationにはUTF-16範囲を渡す。
    // 一致した範囲が書記素の途中なら選択できないため、次の一致を探す。
    func search(in storage: KTextStorageReadable, anchorRange: Range<Int>, direction: KDirection) -> Range<Int>? {
        guard anchorRange.lowerBound >= 0, anchorRange.upperBound <= storage.count,
              let coordinates = storage.utf16Coordinates() else { return nil }

        let searchRange: Range<Int>
        switch direction {
        case .forward: searchRange = anchorRange.upperBound..<storage.count
        case .backward: searchRange = 0..<anchorRange.lowerBound
        }

        guard let utf16Range = coordinates.utf16Range(for: searchRange) else { return nil }

        var hit: Range<Int>?
        _regex.enumerateMatches(in: storage.string, options: [.withoutAnchoringBounds],
                                range: NSRange(utf16Range)) { result, _, stop in
            guard let result, let range = Range(result.range),
                  let exact = coordinates.exactRange(forUTF16: range) else { return }
            hit = exact
            if direction == .forward { stop.pointee = true }
        }
        return hit
    }

    // 現在位置そのものの0幅一致なら、書記素単位で一つ先へ進める。
    func searchAdvancingIfNeeded(in storage: KTextStorageReadable, anchorRange: Range<Int>, direction: KDirection) -> Range<Int>? {
        guard let firstHit = search(in: storage, anchorRange: anchorRange, direction: direction) else {
            return nil
        }

        let anchorPosition: Int
        switch direction {
        case .forward: anchorPosition = anchorRange.upperBound
        case .backward: anchorPosition = anchorRange.lowerBound
        }

        if !firstHit.isEmpty || firstHit.lowerBound != anchorPosition {
            return firstHit
        }

        let nextPosition: Int
        switch direction {
        case .forward:
            guard anchorPosition < storage.count else { return nil }
            nextPosition = anchorPosition + 1
        case .backward:
            guard anchorPosition > 0 else { return nil }
            nextPosition = anchorPosition - 1
        }

        return search(in: storage, anchorRange: nextPosition..<nextPosition, direction: direction)
    }

    func containsMatch(in storage: KTextStorageReadable, range: Range<Int>) -> Bool {
        guard let coordinates = storage.utf16Coordinates(),
              let utf16Range = coordinates.utf16Range(for: range) else { return false }
        return _regex.firstMatch(in: storage.string, options: [], range: NSRange(utf16Range)) != nil
    }

    func allMatches(in storage: KTextStorageReadable, range: Range<Int>) -> [Range<Int>]? {
        guard let coordinates = storage.utf16Coordinates(),
              let utf16Range = coordinates.utf16Range(for: range) else { return nil }

        var matches: [Range<Int>] = []
        _regex.enumerateMatches(in: storage.string, options: [], range: NSRange(utf16Range)) { result, _, _ in
            guard let result, let range = Range(result.range),
                  let exact = coordinates.exactRange(forUTF16: range) else { return }
            matches.append(exact)
        }
        return matches
    }

    // 置換は選択範囲の実UTF-8を取得し、従来どおりFoundationで処理。
    // 正規表現の書記素内の部分一致も、別の書記素に拡張して置換しない。
    func replaceAll(in storage: KTextStorageReadable, range: Range<Int>) -> (count: Int, string: String)? {
        guard let substring = storage.stringIfValid(in: range) else { return nil }
        let mutableString = NSMutableString(string: substring)
        let mutableRange = NSRange(location: 0, length: mutableString.length)

        let count = _regex.replaceMatches(
            in: mutableString,
            options: [],
            range: mutableRange,
            withTemplate: _replacementTemplate
        )

        return (count, String(mutableString))
    }
}
