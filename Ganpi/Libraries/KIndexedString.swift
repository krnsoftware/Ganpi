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

    struct EditResult {
        let oldRange: Range<Int>
        let newRange: Range<Int>
        let oldString: String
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

    // MARK: - 編集

    @discardableResult
    func replace(in range: Range<Int>, with string: String) throws -> EditResult {
        let cRange = try Self.makeRange(range)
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

        return EditResult(
            oldRange: Self.makeSwiftRange(result.old_range),
            newRange: Self.makeSwiftRange(result.new_range),
            oldString: oldString
        )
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
