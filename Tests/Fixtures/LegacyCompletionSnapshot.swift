//
//  KCompletionSnapshot.swift
//  Ganpi
//

import Foundation

// 補完候補生成専用の不変スナップショット。編集されるstorageには触れない。
// 現段階ではCharacter配列の値セマンティクスを利用し、非ASCIIを代替バイトに変換しない。
struct KCompletionSnapshot: Sendable {
    private let _characters: ArraySlice<Character>

    init(characters: ArraySlice<Character>) {
        _characters = characters
    }

    var count: Int { _characters.count }

    func character(at index: Int) -> Character? {
        guard index >= 0, index < count else { return nil }
        return _characters[_characters.startIndex + index]
    }

    func ascii(at index: Int) -> UInt8? {
        guard index >= 0, index < count else { return nil }
        return character(at: index)?.singleByteValue
    }

    // 既存の近似的な識別子境界を維持するが、ASCII候補への誤変換は行わない。
    func isApproximateIdentifierStart(at index: Int) -> Bool {
        if let byte = ascii(at: index) { return byte.isIdentStartAZ_ }
        return isNonASCII(at: index)
    }

    func isApproximateIdentifierPart(at index: Int) -> Bool {
        if let byte = ascii(at: index) { return byte.isIdentPartAZ09_ }
        return isNonASCII(at: index)
    }

    private func isNonASCII(at index: Int) -> Bool {
        guard index >= 0, index < count else { return false }
        return character(at: index)?.utf8.contains { $0 >= 0x80 } ?? false
    }

    func asciiBytes(in range: Range<Int>) -> [UInt8]? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        let base = _characters.startIndex
        var result: [UInt8] = []
        result.reserveCapacity(range.count)
        for ch in _characters[(base + range.lowerBound)..<(base + range.upperBound)] {
            guard let byte = ch.singleByteValue else { return nil }
            result.append(byte)
        }
        return result
    }

    // 現在の補完はASCIIに限定する。複数バイトのクラスタを含む接頭辞は対象外。
    static func prefixBytes(_ text: String, characterCount: Int) -> [UInt8]? {
        let bytes = text.utf8
        guard bytes.count == characterCount, bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
        return Array(bytes)
    }

    // 既存の標準補完と同じ識別子走査。非ASCIIを含む語は候補から除外する。
    func defaultCatalog(minWordLength: Int, maxWordLength: Int) -> [[UInt8]] {
        var catalog: Set<[UInt8]> = []
        var i = 0
        while i < count {
            guard isApproximateIdentifierStart(at: i) else {
                i += 1
                continue
            }
            let start = i
            i += 1
            while i < count, isApproximateIdentifierPart(at: i) { i += 1 }

            let length = i - start
            if length >= minWordLength, length <= maxWordLength,
               let bytes = asciiBytes(in: start..<i) {
                catalog.insert(bytes)
            }
        }
        return catalog.sorted { $0.lexicographicallyPrecedes($1) }
    }
}
