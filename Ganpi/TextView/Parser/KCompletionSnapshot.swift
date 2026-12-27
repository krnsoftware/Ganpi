//
//  KCompletionSnapshot.swift
//  Ganpi
//

import Foundation

// 編集可能なstorageから独立した、補完専用の不変スナップショット。
// C側の読取りは内部状態を変更しない。この型は所有ハンドルを公開・編集しない。
struct KCompletionSnapshot: @unchecked Sendable {
    private let _indexed: KIndexedString?

    init(copyOf source: KIndexedString) throws {
        _indexed = try source.clone()
    }

    private init() {
        _indexed = nil
    }

    static var empty: KCompletionSnapshot { KCompletionSnapshot() }

    var count: Int { _indexed?.count ?? 0 }

    func character(at index: Int) -> Character? {
        _indexed?.character(at: index)
    }

    func ascii(at index: Int) -> UInt8? {
        guard let indexed = _indexed else { return nil }
        return try? indexed.ascii(at: index)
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
        guard let indexed = _indexed, index >= 0, index < count,
              let range = try? indexed.skip(in: index..<(index + 1), allowed: [],
                                              includeNonASCII: true) else { return false }
        return !range.isEmpty
    }

    func asciiBytes(in range: Range<Int>) -> [UInt8]? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        if range.isEmpty { return [] }
        guard let indexed = _indexed,
              (try? indexed.byteCount(in: range)) == range.count,
              let text = try? indexed.string(in: range) else { return nil }
        // 1クラスタが1バイトなら真正ASCII。CRLFや非ASCIIは含まれない。
        return Array(text.utf8)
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
