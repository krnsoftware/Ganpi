// KIndexedString.swift
// Ganpi
// libkindstringのSwiftラッパー。

final class KIndexedString {
    enum Failure: Swift.Error, Equatable {
        case notFound
        case invalidArgument
        case invalidUTF8
        case outOfRange
        case overflow
        case noMemory
        case bufferTooSmall
        case unexpectedStatus
        case invalidResult
    }

    enum Direction {
        case forward
        case backward

        fileprivate var cValue: kindstring_direction {
            switch self {
            case .forward: return KINDSTRING_FORWARD
            case .backward: return KINDSTRING_BACKWARD
            }
        }
    }

    // 指定したUTF-8位置が書記素の内部にある場合、どちらの境界を採用するか。
    enum Affinity: Equatable {
        case before
        case after
    }

    struct Boundary {
        let before: Int
        let after: Int

        func index(for affinity: Affinity) -> Int {
            affinity == .before ? before : after
        }
    }

    // ストレージの書記素座標とFoundationのUTF-16座標の対応。
    // 全書記素がUTF-16一単位なら配列を保持しない。
    struct UTF16Coordinates {
        let count: Int
        private let _boundaries: [Int]?

        fileprivate init(count: Int, boundaries: [Int]? = nil) {
            self.count = count
            _boundaries = boundaries
        }

        var utf16Count: Int { _boundaries?.last ?? count }

        func utf16Range(for range: Range<Int>) -> Range<Int>? {
            guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
            guard let boundaries = _boundaries else { return range }
            return boundaries[range.lowerBound]..<boundaries[range.upperBound]
        }

        func boundary(atUTF16 offset: Int) -> Boundary? {
            guard offset >= 0, offset <= utf16Count else { return nil }
            guard let boundaries = _boundaries else {
                return Boundary(before: offset, after: offset)
            }
            var lower = 0
            var upper = count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if boundaries[middle] < offset { lower = middle + 1 } else { upper = middle }
            }
            if boundaries[lower] == offset { return Boundary(before: lower, after: lower) }
            return Boundary(before: lower - 1, after: lower)
        }

        // 一致の両端が書記素境界にある場合だけ、文書の範囲として扱う。
        func exactRange(forUTF16 range: Range<Int>) -> Range<Int>? {
            guard let start = boundary(atUTF16: range.lowerBound),
                  let end = boundary(atUTF16: range.upperBound),
                  start.before == start.after, end.before == end.after else { return nil }
            return start.before..<end.after
        }

        // 内部に入る端点を外側へ丸める。空範囲は後方の境界で空範囲のまま。
        func coveringRange(forUTF16 range: Range<Int>) -> Range<Int>? {
            guard let start = boundary(atUTF16: range.lowerBound),
                  let end = boundary(atUTF16: range.upperBound) else { return nil }
            return range.isEmpty ? end.after..<end.after : start.before..<end.after
        }
    }

    // 編集指示と実際の書記素境界変化を区別して保持する。
    // 元の文書を参照せず、編集後に旧座標を変換するための値型。
    struct EditCoordinates {
        let requestedRange: Range<Int>
        let oldRange: Range<Int>
        let newRange: Range<Int>
        let insertedRange: Range<Int>
        // 入力されたUTF-8そのものの、編集後の文書内のバイト範囲。
        let insertedByteRange: Range<Int>
        let startBoundary: Boundary
        let endBoundary: Boundary
        // 指定範囲の外側で再分割された文字の旧境界の対応。
        fileprivate let _prefix: [Boundary]
        fileprivate let _suffix: [Boundary]

        var caretAfterEdit: Int { endBoundary.after }
        var delta: Int { newRange.count - oldRange.count }

        func adjustedIndex(_ index: Int, affinity: Affinity) -> Int {
            if index < oldRange.lowerBound { return index }
            if index > oldRange.upperBound { return index + delta }

            if index < requestedRange.lowerBound {
                let offset = index - oldRange.lowerBound
                if offset < _prefix.count { return _prefix[offset].index(for: affinity) }
                return newRange.lowerBound
            }
            if index > requestedRange.upperBound {
                let offset = index - requestedRange.upperBound - 1
                if offset < _suffix.count { return _suffix[offset].index(for: affinity) }
                return newRange.upperBound
            }

            if requestedRange.isEmpty {
                return affinity == .before ? startBoundary.before : endBoundary.after
            }
            if index == requestedRange.lowerBound { return startBoundary.index(for: affinity) }
            if index == requestedRange.upperBound { return endBoundary.index(for: affinity) }
            return affinity == .before ? startBoundary.before : endBoundary.after
        }

        // 他のビューの選択範囲を変換する。既存の範囲分類の方針を維持する。
        func adjustedSelection(_ selection: Range<Int>) -> Range<Int> {
            if selection.isEmpty {
                let index = adjustedIndex(selection.lowerBound, affinity: .after)
                return index..<index
            }
            if selection == requestedRange {
                return insertedRange
            }

            let lower: Int
            let upper: Int
            if selection.upperBound <= requestedRange.lowerBound {
                lower = adjustedIndex(selection.lowerBound, affinity: .before)
                // 元の選択内容を含む書記素を選ぶ。境界が消えた場合は外側に丸める。
                upper = selection.upperBound == requestedRange.lowerBound
                    ? startBoundary.after : adjustedIndex(selection.upperBound, affinity: .after)
            } else if selection.lowerBound >= requestedRange.upperBound {
                lower = selection.lowerBound == requestedRange.upperBound
                    ? endBoundary.before : adjustedIndex(selection.lowerBound, affinity: .before)
                upper = adjustedIndex(selection.upperBound, affinity: .after)
            } else if selection.lowerBound <= requestedRange.lowerBound,
                      selection.upperBound >= requestedRange.upperBound {
                lower = adjustedIndex(selection.lowerBound, affinity: .before)
                upper = adjustedIndex(selection.upperBound, affinity: .after)
            } else {
                let index = adjustedIndex(selection.upperBound, affinity: .after)
                return index..<index
            }
            return lower..<max(lower, upper)
        }
    }

    struct EditResult {
        let coordinates: EditCoordinates
        let oldString: String

        var oldRange: Range<Int> { coordinates.oldRange }
        var newRange: Range<Int> { coordinates.newRange }
    }

    struct ScanResult {
        let index: Int
        let ascii: UInt8
    }

    // ハンドルはこのインスタンスが単独で所有する。
    // 同一インスタンスに対する編集と他のアクセスは利用側が排他する。
    private let _handle: OpaquePointer

    // MARK: - 生成・破棄

    init(_ string: String = "") throws {
        var handle: OpaquePointer?
        try Self.withUTF8(of: string) { input in
            try Self.check(kindstring_create(input, &handle))
        }
        guard let handle else { throw Failure.invalidResult }
        _handle = handle
    }

    private init(handle: OpaquePointer) {
        _handle = handle
    }

    deinit {
        kindstring_destroy(_handle)
    }

    func clone() throws -> KIndexedString {
        var handle: OpaquePointer?
        try Self.check(kindstring_clone(_handle, &handle))
        guard let handle else { throw Failure.invalidResult }
        return KIndexedString(handle: handle)
    }

    // MARK: - 容量・情報取得

    var count: Int {
        kindstring_count(_handle)
    }

    var byteCount: Int {
        kindstring_byte_count(_handle)
    }

    func byteCount(in range: Range<Int>) throws -> Int {
        let cRange = try Self.makeRange(range)
        var result = 0
        try Self.check(kindstring_range_byte_count(_handle, cRange, &result))
        return result
    }

    func shrinkToFit() throws {
        try Self.check(kindstring_shrink_to_fit(_handle))
    }

    // MARK: - 文字列取得

    func string(in range: Range<Int>) throws -> String {
        let cRange = try Self.makeRange(range)
        var length = 0
        try Self.check(kindstring_range_byte_count(_handle, cRange, &length))
        if length == 0 { return "" }

        // Swift StringのUTF-8領域に直接コピーする。
        return try String(unsafeUninitializedCapacity: length) { buffer in
            var output = kindstring_utf8_buffer(
                data: buffer.baseAddress,
                capacity: buffer.count,
                byte_count: 0
            )
            try Self.check(kindstring_copy_utf8(_handle, cRange, &output))
            guard output.byte_count == length else { throw Failure.invalidResult }
            return output.byte_count
        }
    }

    func string() throws -> String {
        try string(in: 0..<count)
    }

    // Swiftとlibgraphemeの境界が違う場合、単一Characterには変換できない。
    // 一部だけを返して文字を失うことはしない。
    func character(at index: Int) -> Character? {
        guard index >= 0, index < count else { return nil }
        if let byte = try? ascii(at: index) {
            return Character(UnicodeScalar(Int(byte))!)
        }
        guard let text = try? string(in: index..<(index + 1)),
              let character = text.first, character.utf8.count == text.utf8.count else { return nil }
        return character
    }

    // 単独の座標変換では全文の対応表を作らない。
    func utf16Length(in range: Range<Int>) throws -> Int {
        if try byteCount(in: range) == range.count { return range.count }
        return try string(in: range).utf16.count
    }

    // 範囲先頭を0とした各書記素境界のUTF-16位置（末尾の番兵を含む）。
    // SwiftのCharacter列挙ではなくC側の確定済みバイト境界を使う。
    func utf16Boundaries(in range: Range<Int>, source: String? = nil) throws -> [Int] {
        let length = try byteCount(in: range)
        if length == range.count {
            return Array(0...range.count)
        }
        var text: String
        if let source {
            text = source // 呼出側で取得した同じ範囲のUTF-8
        } else {
            text = try string(in: range)
        }
        return try text.withUTF8 { bytes in
            guard bytes.count == length else { throw Failure.invalidResult }
            var boundaries: [Int] = [0]
            boundaries.reserveCapacity(range.count + 1)
            var byteIndex = 0
            var utf16Index = 0
            for end in (range.lowerBound + 1)...range.upperBound {
                let offset = try byteCount(in: range.lowerBound..<end)
                guard byteIndex < offset, offset <= bytes.count else { throw Failure.invalidResult }
                while byteIndex < offset {
                    let byte = bytes[byteIndex]
                    // UTF-8の継続バイト以外がUnicodeスカラーの開始位置。
                    if byte & 0xC0 != 0x80 {
                        utf16Index += byte >= 0xF0 ? 2 : 1
                    }
                    byteIndex += 1
                }
                boundaries.append(utf16Index)
            }
            return boundaries
        }
    }

    // sourceは同一の書記素列を取得済みの場合だけ渡す。
    func utf16Coordinates(source: String? = nil) throws -> UTF16Coordinates {
        let text: String
        if let source { text = source } else { text = try string() }
        guard text.utf8.count == byteCount else { throw Failure.invalidResult }
        let length = text.utf16.count
        if length == count {
            return UTF16Coordinates(count: count)
        }
        let boundaries = try utf16Boundaries(in: 0..<count, source: text)
        guard boundaries.last == length else { throw Failure.invalidResult }
        return UTF16Coordinates(count: count, boundaries: boundaries)
    }

    // MARK: - 編集

    @discardableResult
    func replace(in range: Range<Int>, with string: String) throws -> EditResult {
        let cRange = try Self.makeRange(range)
        let startByte = try byteCount(in: 0..<range.lowerBound)
        let removedBytes = try byteCount(in: range)
        let insertedBytes = string.utf8.count
        var result = kindstring_edit_result()
        defer { kindstring_edit_result_dispose(&result) }

        try Self.withUTF8(of: string) { input in
            try Self.check(kindstring_replace(_handle, cRange, input, &result))
        }

        // 変更前のUTF-8データは、C側の所有領域を破棄する前にコピーする。
        let oldString: String
        if result.old_utf8.byte_count == 0 {
            oldString = ""
        } else {
            let bytes = UnsafeBufferPointer(
                start: result.old_utf8.data,
                count: result.old_utf8.byte_count
            )
            oldString = String(decoding: bytes, as: UTF8.self)
        }

        let coordinates = editCoordinates(
            requestedRange: range,
            oldRange: Self.makeSwiftRange(result.old_range),
            newRange: Self.makeSwiftRange(result.new_range),
            oldString: oldString,
            startByte: startByte,
            removedBytes: removedBytes,
            insertedBytes: insertedBytes
        )
        return EditResult(coordinates: coordinates, oldString: oldString)
    }

    // 編集後のUTF-8位置を、その位置を挟む書記素境界に変換する。
    // 範囲とバイト位置は成功したCの編集結果から取得している。
    private func boundary(at byteOffset: Int, in range: Range<Int>) -> Boundary {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let offset = try! byteCount(in: 0..<middle)
            if offset < byteOffset { lower = middle + 1 } else { upper = middle }
        }
        let offset = try! byteCount(in: 0..<lower)
        precondition(offset >= byteOffset)
        if offset == byteOffset { return Boundary(before: lower, after: lower) }
        precondition(lower > range.lowerBound)
        return Boundary(before: lower - 1, after: lower)
    }

    // UTF-8バイト範囲を、それを覆う最小の書記素範囲へ変換する。
    // 空範囲の場合は後方の境界へ丸め、空範囲のまま返す。
    func rangeCoveringUTF8Bytes(_ byteRange: Range<Int>) throws -> Range<Int> {
        guard byteRange.lowerBound >= 0, byteRange.upperBound <= byteCount else {
            throw Failure.outOfRange
        }
        let end = boundary(at: byteRange.upperBound, in: 0..<count).after
        if byteRange.isEmpty { return end..<end }
        let start = boundary(at: byteRange.lowerBound, in: 0..<count).before
        return start..<end
    }

    private func editCoordinates(requestedRange: Range<Int>, oldRange: Range<Int>,
                                 newRange: Range<Int>, oldString: String,
                                 startByte: Int, removedBytes: Int,
                                 insertedBytes: Int) -> EditCoordinates {
        // 指示範囲の外側が変化していなければ両端は確定済みの境界。
        if requestedRange == oldRange {
            return EditCoordinates(requestedRange: requestedRange, oldRange: oldRange,
                                   newRange: newRange, insertedRange: newRange,
                                   insertedByteRange: startByte..<(startByte + insertedBytes),
                                   startBoundary: Boundary(before: newRange.lowerBound, after: newRange.lowerBound),
                                   endBoundary: Boundary(before: newRange.upperBound, after: newRange.upperBound),
                                   _prefix: [], _suffix: [])
        }
        let start = boundary(at: startByte, in: newRange)
        let end = boundary(at: startByte + insertedBytes, in: newRange)
        let insertedRange = insertedBytes == 0
            ? end.after..<end.after : start.before..<end.after

        // 実範囲の拡張部分だけを再取得して、元の境界位置を復元する。
        // 通常の編集（拡張なし）では追加のハンドルは生成しない。
        var prefix: [Boundary] = []
        var suffix: [Boundary] = []
        let actualStartByte = try! byteCount(in: 0..<newRange.lowerBound)
        let prefixBytes = startByte - actualStartByte
        let suffixBytes = oldString.utf8.count - prefixBytes - removedBytes
        let prefixCount = requestedRange.lowerBound - oldRange.lowerBound
        let suffixCount = oldRange.upperBound - requestedRange.upperBound

        if prefixCount > 0, prefixBytes >= 0 {
            let text = String(decoding: oldString.utf8.prefix(prefixBytes), as: UTF8.self)
            if let indexed = try? KIndexedString(text), indexed.count == prefixCount {
                prefix = (0..<prefixCount).map {
                    let offset = try! indexed.byteCount(in: 0..<$0)
                    return boundary(at: actualStartByte + offset, in: newRange)
                }
            }
        }
        if suffixCount > 0, suffixBytes >= 0 {
            let text = String(decoding: oldString.utf8.suffix(suffixBytes), as: UTF8.self)
            if let indexed = try? KIndexedString(text), indexed.count == suffixCount {
                suffix = (1...suffixCount).map {
                    let offset = try! indexed.byteCount(in: 0..<$0)
                    return boundary(at: startByte + insertedBytes + offset, in: newRange)
                }
            }
        }

        // 拡張部分の再構築に失敗した場合も、adjustedIndexは実範囲の境界に退避する。
        return EditCoordinates(requestedRange: requestedRange, oldRange: oldRange,
                               newRange: newRange, insertedRange: insertedRange,
                               insertedByteRange: startByte..<(startByte + insertedBytes),
                               startBoundary: start, endBoundary: end,
                               _prefix: prefix, _suffix: suffix)
    }

    // MARK: - 検索・比較

    func find(_ needle: String, in range: Range<Int>,
              direction: Direction = .forward) throws -> Range<Int>? {
        let cRange = try Self.makeRange(range)
        var result = kindstring_range()
        let status = Self.withUTF8(of: needle) { input in
            kindstring_find(_handle, cRange, input, direction.cValue, &result)
        }
        if status == KINDSTRING_NOT_FOUND { return nil }
        try Self.check(status)
        return Self.makeSwiftRange(result)
    }

    // 比較結果は-1、0、1。Unicodeの正規化は行わない。
    func compare(_ range: Range<Int>, with string: String) throws -> Int {
        let cRange = try Self.makeRange(range)
        var result: Int32 = 0
        try Self.withUTF8(of: string) { input in
            try Self.check(kindstring_compare(_handle, cRange, input, &result))
        }
        return Int(result)
    }

    func compare(_ range: Range<Int>, with other: KIndexedString,
                 in otherRange: Range<Int>) throws -> Int {
        let left = try Self.makeRange(range)
        let right = try Self.makeRange(otherRange)
        var result: Int32 = 0
        try Self.check(kindstring_compare_ranges(_handle, left, other._handle, right, &result))
        return Int(result)
    }

    // MARK: - 字句走査

    func ascii(at index: Int) throws -> UInt8? {
        guard index >= 0 else { throw Failure.outOfRange }
        var result: UInt8 = 0
        let status = kindstring_ascii_at(_handle, index, &result)
        if status == KINDSTRING_NOT_FOUND { return nil }
        try Self.check(status)
        return result
    }

    func scan(in range: Range<Int>, targets: [UInt8],
              escape: UInt8? = nil) throws -> ScanResult? {
        let cRange = try Self.makeRange(range)
        var result = kindstring_scan_result()
        let escapeValue = escape.map { Int32($0) } ?? Int32(KINDSTRING_NO_ESCAPE)
        let status = Self.withBytes(targets) { input in
            kindstring_scan(_handle, cRange, input, escapeValue, &result)
        }
        if status == KINDSTRING_NOT_FOUND { return nil }
        try Self.check(status)
        return ScanResult(index: result.index, ascii: result.ascii)
    }

    func skip(in range: Range<Int>, allowed: [UInt8],
              includeNonASCII: Bool = false,
              direction: Direction = .forward) throws -> Range<Int> {
        let cRange = try Self.makeRange(range)
        var result = kindstring_range()
        try Self.withBytes(allowed) { input in
            try Self.check(kindstring_skip(
                _handle, cRange, input, includeNonASCII, direction.cValue, &result
            ))
        }
        return Self.makeSwiftRange(result)
    }

    // MARK: - C APIとの境界

    private static func makeRange(_ range: Range<Int>) throws -> kindstring_range {
        guard range.lowerBound >= 0, range.upperBound >= range.lowerBound else {
            throw Failure.outOfRange
        }
        return kindstring_range(start: range.lowerBound, end: range.upperBound)
    }

    private static func makeSwiftRange(_ range: kindstring_range) -> Range<Int> {
        range.start..<range.end
    }

    // 渡したポインタはクロージャの実行中だけ利用する。
    private static func withUTF8<T>(of string: String,
                                    _ body: (kindstring_utf8) throws -> T) rethrows -> T {
        var value = string
        return try value.withUTF8 { bytes in
            try body(kindstring_utf8(data: bytes.baseAddress, byte_count: bytes.count))
        }
    }

    private static func withBytes<T>(_ bytes: [UInt8],
                                     _ body: (kindstring_utf8) throws -> T) rethrows -> T {
        try bytes.withUnsafeBufferPointer { buffer in
            try body(kindstring_utf8(data: buffer.baseAddress, byte_count: buffer.count))
        }
    }

    private static func check(_ status: kindstring_status) throws {
        switch status {
        case KINDSTRING_OK: return
        case KINDSTRING_NOT_FOUND: throw Failure.notFound
        case KINDSTRING_INVALID_ARGUMENT: throw Failure.invalidArgument
        case KINDSTRING_INVALID_UTF8: throw Failure.invalidUTF8
        case KINDSTRING_OUT_OF_RANGE: throw Failure.outOfRange
        case KINDSTRING_OVERFLOW: throw Failure.overflow
        case KINDSTRING_NO_MEMORY: throw Failure.noMemory
        case KINDSTRING_BUFFER_TOO_SMALL: throw Failure.bufferTooSmall
        default: throw Failure.unexpectedStatus
        }
    }
}
