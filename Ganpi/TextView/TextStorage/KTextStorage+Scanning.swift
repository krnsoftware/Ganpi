// KTextStorage+Scanning.swift
// Ganpi
//
// 文字列の検索・比較・字句走査。現行の文字列実体に対する実装。

extension KTextStorage {

    // MARK: - ASCII

    // 単独ASCIIクラスタのみを返す。CRLFや結合文字は対象外。
    func ascii(at index: Int) -> UInt8? {
        guard index >= 0, index < count else { return nil }

        let byte = skeletonString[index]
        if byte == 0x61, characterSlice[index].utf8.count != 1 {
            return nil
        }
        return byte
    }

    // MARK: - 検索・比較

    // UTF-8実体の完全一致。既存の文字位置を使用し、正規化しない。
    // 空のneedle、範囲外、検索結果なしはnil。
    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>? {
        guard isValidScanningRange(range) else { return nil }
        guard !needle.isEmpty else {
            log("Empty search string.", from: self)
            return nil
        }

        let needleBytes = Array(needle.utf8)
        let bytes = skeletonString.bytes
        let characters = characterSlice

        switch direction {
        case .forward:
            for start in range {
                let result = Self.compareUTF8Prefix(needleBytes, in: start..<range.upperBound,
                                                    bytes: bytes, characters: characters)
                if result.order == 0 { return start..<result.endIndex }
            }
        case .backward:
            for start in range.reversed() {
                let result = Self.compareUTF8Prefix(needleBytes, in: start..<range.upperBound,
                                                    bytes: bytes, characters: characters)
                if result.order == 0 { return start..<result.endIndex }
            }
        }
        return nil
    }

    // UTF-8バイト列として辞書順比較する。-1、0、1を返す。
    // 範囲外ではnil（不正な範囲を一致とみなさない）。
    func compare(_ range: Range<Int>, with string: String) -> Int? {
        guard isValidScanningRange(range) else { return nil }

        let result = Self.compareUTF8Prefix(Array(string.utf8), in: range,
                                            bytes: skeletonString.bytes, characters: characterSlice)
        if result.order == 0, result.endIndex < range.upperBound { return 1 }
        return result.order
    }

    // rangeの先頭とneedleを比較する。完全一致が文字境界で終了した場合だけ0を返す。
    // needleより後ろに文字が残る場合も前方一致として0を返す。
    // 通常のASCIIはSkeletonで比較し、代替値と衝突する箇所だけUTF-8実体を参照する。
    private static func compareUTF8Prefix(_ needle: [UInt8], in range: Range<Int>,
                                          bytes: [UInt8], characters: ArraySlice<Character>)
    -> (order: Int, endIndex: Int) {
        var offset = 0
        var index = range.lowerBound

        while index < range.upperBound, offset < needle.count {
            let raw = bytes[index]
            if raw != 0x61 {
                let expected = needle[offset]
                if raw != expected { return (raw < expected ? -1 : 1, index) }
                offset += 1
            } else {
                for byte in characters[index].utf8 {
                    // needleが書記素クラスタの途中で終わる場合は前方一致ではない。
                    if offset == needle.count { return (1, index) }
                    let expected = needle[offset]
                    if byte != expected { return (byte < expected ? -1 : 1, index) }
                    offset += 1
                }
            }
            index += 1
        }

        return (offset == needle.count ? 0 : -1, index)
    }

    // MARK: - 字句走査

    // 前方走査。エスケープ文字自身と直後の1文字は検出しない。
    // 走査の開始時点ではエスケープされていないものとする。
    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)? {
        guard isValidScanningRange(range) else { return nil }
        guard targets.allSatisfy({ $0 < 0x80 }), escape.map({ $0 < 0x80 }) ?? true else {
            log("Invalid ASCII scan arguments.", from: self)
            return nil
        }
        guard !range.isEmpty, !targets.isEmpty else { return nil }

        let targetSet = Set(targets)
        let bytes = skeletonString.bytes
        let characters = characterSlice
        var index = range.lowerBound

        while index < range.upperBound {
            let raw = bytes[index]
            let isEscape = raw == escape
            let isTarget = targetSet.contains(raw)

            if isEscape || isTarget {
                // aと非ASCIIの衝突は、実際に判定対象となる場合のみ確認する。
                if raw == 0x61, characters[index].utf8.count != 1 {
                    index += 1
                    continue
                }
                if isEscape {
                    index += 1
                    if index < range.upperBound { index += 1 }
                    continue
                }
                return (index, raw)
            }

            index += 1
        }

        return nil
    }

    // 指定文字集合を前方または後方へ読み飛ばし、その範囲を返す。
    // includeNonASCIIでもCRLFは読み飛ばさない。範囲外・不正なallowedはnil。
    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool,
              direction: KDirection) -> Range<Int>? {
        guard isValidScanningRange(range) else { return nil }
        guard allowed.allSatisfy({ $0 < 0x80 }) else {
            log("Invalid ASCII skip arguments.", from: self)
            return nil
        }

        let allowedSet = Set(allowed)
        let allowsA = allowedSet.contains(0x61)
        let bytes = skeletonString.bytes
        let characters = characterSlice

        func isAllowed(at index: Int) -> Bool {
            let raw = bytes[index]
            if raw != 0x61 { return allowedSet.contains(raw) }
            if !allowsA, !includeNonASCII { return false }

            let utf8 = characters[index].utf8
            if utf8.count == 1 { return allowsA }
            // CRLFは複数バイトだが、非ASCIIバイトを含まない。
            return includeNonASCII && utf8.contains(where: { $0 >= 0x80 })
        }

        switch direction {
        case .forward:
            var index = range.lowerBound
            while index < range.upperBound, isAllowed(at: index) { index += 1 }
            return range.lowerBound..<index
        case .backward:
            var index = range.upperBound
            while index > range.lowerBound, isAllowed(at: index - 1) { index -= 1 }
            return index..<range.upperBound
        }
    }

    private func isValidScanningRange(_ range: Range<Int>) -> Bool {
        guard range.lowerBound >= 0, range.upperBound <= count else {
            log("Range out of bounds.", from: self)
            return false
        }
        return true
    }
}
