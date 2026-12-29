// Stage 4b：実KTextStorage、KIndexedString、KUndoManager、KCompletionSnapshotの統合試験。
// UI全体や構文パーサーの代わりに最小限のスタブをリンクする。
// 実際の文字列取得、走査、通知、行インデックス、Undo、属性付与を試験する。
import Cocoa
import CoreText

func log(_ message: String, from: Any? = nil) {}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var deleteBuffer = ""
}

enum KSyntaxType {
    case plain
    func makeParser(storage: KTextStorageReadable) -> KSyntaxParser {
        KSyntaxParserPlain(storage: storage)
    }
}

struct KAttributedSpan {
    let range: Range<Int>
    let attributes: [NSAttributedString.Key: Any]
}

class KSyntaxParser {
    var type: KSyntaxType { .plain }
    var baseTextColor: NSColor { .textColor }
    var edits: [(Range<Int>, Int)] = []
    var spans: [KAttributedSpan] = []
    func noteEdit(oldRange: Range<Int>, newCount: Int) { edits.append((oldRange, newCount)) }
    func ensureUpToDate(for range: Range<Int>) {}
    func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] { spans }
    func wordRange(at index: Int) -> Range<Int>? { nil }
}

final class KSyntaxParserPlain: KSyntaxParser {
    init(storage: KTextStorageReadable) {}
}

final class KInvisibleCharacters {
    init(syntaxType: KSyntaxType, attributes: [NSAttributedString.Key: Any]) {}
}

final class KPreference {
    enum FontKey { case parserFont }
    enum StringKey { case parserFontCascade }
    static let shared = KPreference()
    var fontCascade = "?"
    func font(_ key: FontKey) -> NSFont { .monospacedSystemFont(ofSize: 12, weight: .regular) }
    func string(_ key: StringKey) -> String { fontCascade }
}

final class Observer {
    var infos: [KStorageModifiedInfo] = []
}

@main
struct KIndexedStorageTests {
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool,
                      _ message: String, line: Int = #line) {
        checks += 1
        precondition(condition(), "\(message) (line \(line))")
    }

    static func sameBytes(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    static func reset(_ storage: KTextStorage, to source: String, observer: Observer) {
        check(storage.replaceString(in: 0..<storage.count, with: source), "Reset")
        storage.resetUndoHistory()
        storage.parser.edits.removeAll()
        observer.infos.removeAll()
    }

    // 比較用の独立ハンドルは編集結果からではなく、毎回全文を生成し直す。
    static func verify(_ storage: KTextStorage, source: String) throws {
        let reference = try KIndexedString(source)
        let n = reference.count
        check(storage.count == n, "Grapheme count")
        check(sameBytes(storage.string, source), "Full UTF-8")
        check(sameBytes(storage.string(in: 0..<n), source), "Range UTF-8")
        var newlines: [Int] = []
        var boundaries = [0]
        for i in 0..<n {
            let part = try reference.string(in: i..<(i + 1))
            let actual = storage.stringIfValid(in: i..<(i + 1))
            check(actual.map { sameBytes($0, part) } == true, "Cluster UTF-8")
            let ascii = try reference.ascii(at: i)
            check(storage.ascii(at: i) == ascii, "ASCII")
            if ascii == FC.lf { newlines.append(i) }
            boundaries.append(boundaries.last! + part.utf16.count)
            if let first = part.first, first.utf8.count == part.utf8.count {
                check(storage[i].map { sameBytes(String($0), part) } == true, "Character")
            } else {
                check(storage[i] == nil, "Unrepresentable Character must not truncate UTF-8")
            }
        }
        check(storage.utf16Boundaries(in: 0..<n) == boundaries, "UTF-16 boundaries")
        // 全文の座標表を作る前の、通常入力で使う座標変換も確認。
        for i in 0...n {
            check(storage.utf16Range(for: i..<n) == boundaries[i]..<boundaries.last!,
                  "Direct UTF-16 range")
        }
        guard let coordinates = storage.utf16Coordinates() else {
            preconditionFailure("Missing UTF-16 coordinate map")
        }
        check(coordinates.count == n && coordinates.utf16Count == boundaries.last!, "UTF-16 coordinate lengths")
        for i in 0...n {
            let range = i..<n
            let utf16Range = boundaries[i]..<boundaries.last!
            check(coordinates.utf16Range(for: range) == utf16Range, "UTF-16 coordinate conversion")
            check(coordinates.exactRange(forUTF16: utf16Range) == range, "Exact reverse conversion")
        }
        for offset in 0...boundaries.last! {
            let floor = boundaries.lastIndex(where: { $0 <= offset })!
            let ceil = boundaries.firstIndex(where: { $0 >= offset })!
            let point = coordinates.boundary(atUTF16: offset)
            check(point?.before == floor && point?.after == ceil, "UTF-16 boundary")
            check(coordinates.coveringRange(forUTF16: offset..<offset) == ceil..<ceil, "Empty UTF-16 range")
            let exact: Range<Int>? = floor == ceil ? floor..<floor : nil
            check(coordinates.exactRange(forUTF16: offset..<offset) == exact, "Exact UTF-16 point")
            if offset < boundaries.last! {
                let end = boundaries.firstIndex(where: { $0 >= offset + 1 })!
                check(coordinates.coveringRange(forUTF16: offset..<(offset + 1)) == floor..<end,
                      "Covering UTF-16 range")
            }
        }
        check(coordinates.utf16Range(for: -1..<0) == nil, "Reject invalid grapheme range")
        check(coordinates.boundary(atUTF16: coordinates.utf16Count + 1) == nil, "Reject invalid UTF-16 offset")

        for i in 0...n {
            let expected = boundaries[i...].map { $0 - boundaries[i] }
            check(storage.utf16Boundaries(in: i..<n) == expected, "Relative UTF-16 boundaries")
        }
        check(storage.newlineIndices == newlines, "LF indices")
        check(storage.hardLineCount == newlines.count + 1, "Hard line count")
        for i in 0...n {
            check(storage.lineIndex(at: i) == newlines.filter { $0 < i }.count, "Line index")
        }
        for line in 0...newlines.count {
            let lower = line == 0 ? 0 : newlines[line - 1] + 1
            let upper = line == newlines.count ? n : newlines[line]
            check(storage.lineRange(atLineIndex: line) == lower..<upper, "Physical line range")
        }
        check(storage[-1] == nil && storage[n] == nil, "Invalid character")
        check(storage.stringIfValid(in: -1..<0) == nil, "Invalid range")
        check(storage.stringIfValid(in: n..<(n + 1)) == nil, "Invalid range")
        check(sameBytes(storage.string(in: -2..<(n + 2)), source), "Clamped range")
    }

    // 旧・新の全文から独立にバイト位置を列挙し、挿入範囲と旧座標の変換を照合。
    static func verifyCoordinates(_ coordinates: KIndexedString.EditCoordinates,
                                  source: String, requested: Range<Int>, replacement: String,
                                  target: String) throws {
        let old = try KIndexedString(source)
        let new = try KIndexedString(target)
        let oldOffsets = try (0...old.count).map { try old.byteCount(in: 0..<$0) }
        let newOffsets = try (0...new.count).map { try new.byteCount(in: 0..<$0) }
        let startByte = oldOffsets[requested.lowerBound]
        let oldEndByte = oldOffsets[requested.upperBound]
        let newEndByte = startByte + replacement.utf8.count
        func floor(_ offset: Int) -> Int {
            newOffsets.lastIndex(where: { $0 <= offset })!
        }
        func ceil(_ offset: Int) -> Int {
            newOffsets.firstIndex(where: { $0 >= offset })!
        }
        check(coordinates.requestedRange == requested, "Requested edit range")
        check(coordinates.startBoundary.before == floor(startByte) &&
              coordinates.startBoundary.after == ceil(startByte), "Start boundary")
        check(coordinates.endBoundary.before == floor(newEndByte) &&
              coordinates.endBoundary.after == ceil(newEndByte), "End boundary")
        check(coordinates.caretAfterEdit == ceil(newEndByte), "Caret after edit")
        let expectedInserted = replacement.isEmpty
            ? ceil(newEndByte)..<ceil(newEndByte) : floor(startByte)..<ceil(newEndByte)
        check(coordinates.insertedRange == expectedInserted, "Inserted range")
        check(coordinates.insertedByteRange == startByte..<newEndByte, "Inserted UTF-8 bytes")
        // UTF-8の途中から始まる/終わる部分範囲や、空の範囲の変換も検証。
        for i in 0...target.utf8.count {
            let empty = try new.rangeCoveringUTF8Bytes(i..<i)
            check(empty == ceil(i)..<ceil(i), "Empty byte range")
            if i < target.utf8.count {
                let covering = try new.rangeCoveringUTF8Bytes(i..<(i + 1))
                check(covering == floor(i)..<ceil(i + 1), "Single byte range")
            }
        }

        for i in 0...old.count {
            let before: Int
            let after: Int
            if i < requested.lowerBound {
                before = floor(oldOffsets[i])
                after = ceil(oldOffsets[i])
            } else if i > requested.upperBound {
                let offset = oldOffsets[i] - oldEndByte + newEndByte
                before = floor(offset)
                after = ceil(offset)
            } else if requested.isEmpty {
                before = floor(startByte)
                after = ceil(newEndByte)
            } else if i == requested.lowerBound {
                before = floor(startByte)
                after = ceil(startByte)
            } else if i == requested.upperBound {
                before = floor(newEndByte)
                after = ceil(newEndByte)
            } else {
                before = floor(startByte)
                after = ceil(newEndByte)
            }
            check(coordinates.adjustedIndex(i, affinity: .before) == before, "Before affinity")
            check(coordinates.adjustedIndex(i, affinity: .after) == after, "After affinity")
        }

        // どの旧選択範囲も新しい文書の範囲外へ出ない。
        for i in 0...old.count {
            for j in i...old.count {
                let selection = coordinates.adjustedSelection(i..<j)
                check(selection.lowerBound >= 0 && selection.upperBound <= new.count,
                      "Adjusted selection bounds")
            }
        }
    }

    static func testEdit(_ storage: KTextStorage, observer: Observer,
                         source: String, range: Range<Int>, replacement: String,
                         expectedOld: Range<Int>? = nil, expectedNew: Range<Int>? = nil) throws {
        reset(storage, to: source, observer: observer)
        try verify(storage, source: source) // 編集前の遅延キャッシュも生成する。
        let reference = try KIndexedString(source)
        let prefix = try reference.string(in: 0..<range.lowerBound)
        let suffix = try reference.string(in: range.upperBound..<reference.count)
        let expected = prefix + replacement + suffix
        let edit = try reference.replace(in: range, with: replacement)
        if let expectedOld { check(edit.oldRange == expectedOld, "Expected old range") }
        if let expectedNew { check(edit.newRange == expectedNew, "Expected new range") }
        let oldPart = try KIndexedString(edit.oldString)
        let newPart = try reference.string(in: edit.newRange)
        let newPartIndexed = try KIndexedString(newPart)
        func lfCount(_ indexed: KIndexedString) throws -> Int {
            try (0..<indexed.count).filter { try indexed.ascii(at: $0) == FC.lf }.count
        }
        let deleted = try lfCount(oldPart)
        let inserted = try lfCount(newPartIndexed)
        let origin = ObjectIdentifier(observer)
        guard let result = storage.replaceStringWithResult(in: range, with: replacement, origin: origin) else {
            preconditionFailure("Edit")
        }
        try verify(storage, source: expected)
        try verifyCoordinates(result.coordinates, source: source, requested: range,
                              replacement: replacement, target: expected)
        check(observer.infos.count == 1 && storage.parser.edits.count == 1, "One notification")
        let info = observer.infos[0]
        check(info.origin == origin && result.origin == origin, "Edit origin")
        check(info.coordinates.insertedRange == result.coordinates.insertedRange, "Returned edit coordinates")
        check(info.coordinates.oldRange == edit.oldRange && info.coordinates.newRange == edit.newRange, "Notification edit ranges")
        check(info.deletedNewlineCount == deleted && info.insertedNewlineCount == inserted, "Notification LF counts")
        check(storage.parser.edits[0].0 == edit.oldRange && storage.parser.edits[0].1 == edit.newRange.count, "Parser edit")
        if sameBytes(source, expected) {
            check(!storage.canUndo() && !storage.canRedo(), "No-op has no Undo/Redo history")
        } else {
            check(storage.undo(), "Undo")
            try verify(storage, source: source)
            check(storage.redo(), "Redo")
            try verify(storage, source: expected)
        }
        let notificationCount = observer.infos.count
        check(!storage.replaceString(in: -1..<0, with: "X"), "Reject invalid edit")
        check(observer.infos.count == notificationCount && sameBytes(storage.string, expected), "Failed edit is inert")
    }

    // 複合編集（移動・交換）で入力したUTF-8の一部だけを選択する。
    // UIをリンクせず、実KTextStorageの編集・座標変換・Undo/Redoを照合する。
    static func testCompositeEdit(_ storage: KTextStorage, observer: Observer,
                                  source: String, range: Range<Int>, replacement: String,
                                  bytes: Range<Int>, target: String,
                                  expectedSelection: Range<Int>) throws {
        reset(storage, to: source, observer: observer)
        guard let info = storage.replaceStringWithResult(in: range, with: replacement,
                                                          origin: ObjectIdentifier(observer)) else {
            preconditionFailure("Composite edit")
        }
        try verify(storage, source: target)
        let start = info.coordinates.insertedByteRange.lowerBound
        let absolute = (start + bytes.lowerBound)..<(start + bytes.upperBound)
        check(storage.rangeCoveringUTF8Bytes(absolute) == expectedSelection, "Composite selection")
        check(storage.rangeCoveringUTF8Bytes(-1..<0) == nil, "Reject negative byte offset")
        let end = target.utf8.count
        check(storage.rangeCoveringUTF8Bytes(end..<(end + 1)) == nil, "Reject excess byte offset")
        check(observer.infos.count == 1, "Composite edit notification")
        check(storage.undo(), "Undo composite edit")
        try verify(storage, source: source)
        check(storage.redo(), "Redo composite edit")
        try verify(storage, source: target)
    }

    // 2つのビューを模した同一ストレージの編集。履歴は共有し、通知元だけ区別する。
    static func testSharedUndo(_ storage: KTextStorage, observer: Observer) throws {
        reset(storage, to: "abcde", observer: observer)
        let other = Observer()
        storage.addObserver(other) { [weak other] note in
            if case .textChanged(let info) = note { other?.infos.append(info) }
        }
        defer { storage.removeObserver(other) }
        let first = ObjectIdentifier(observer)
        let second = ObjectIdentifier(other)

        check(!storage.canUndo() && !storage.canRedo(), "Empty history after loading")
        let move = storage.replaceStringWithResult(in: 1..<5, with: "debc", origin: first)
        check(move?.origin == first && storage.string == "adebc", "Move from first view")

        // 現行の時間ベースのUndoグループを明示的に分ける。
        Thread.sleep(forTimeInterval: 0.35)
        let copy = storage.replaceStringWithResult(in: 0..<0, with: "bc", origin: second)
        check(copy?.origin == second && storage.string == "bcadebc", "Copy from second view")
        check(observer.infos.count == 2 && other.infos.count == 2, "Two edits, two notifications per view")

        check(storage.undo(origin: second), "Undo copy")
        try verify(storage, source: "adebc")
        check(storage.canUndo(), "One group remains")
        check(storage.undo(origin: second), "Undo move from second view")
        try verify(storage, source: "abcde")
        check(!storage.canUndo() && storage.canRedo(), "Exactly two Undo groups")
        check(storage.redo(origin: first), "Redo move")
        try verify(storage, source: "adebc")
        check(storage.redo(origin: first), "Redo copy")
        try verify(storage, source: "bcadebc")
        check(!storage.canRedo() && storage.canUndo(), "Exactly two Redo groups")

        let expected = [first, second, second, second, first, first]
        check(observer.infos.map { $0.origin } == expected.map { Optional($0) },
              "Undo and Redo carry the current initiating view")
        check(other.infos.map { $0.origin } == expected.map { Optional($0) },
              "Both observers receive the same editing origin")
    }

    // 初回の空入力、同一内容への置換、分割ビュー間のコピーとUndoを組み合わせる。
    static func testNoOpUndo(_ storage: KTextStorage, observer: Observer) throws {
        reset(storage, to: "abc", observer: observer)
        let first = ObjectIdentifier(observer)
        let other = Observer()
        let second = ObjectIdentifier(other)
        check(storage.replaceStringWithResult(in: 0..<0, with: "", origin: first) != nil, "Empty input")
        check(storage.replaceStringWithResult(in: 0..<3, with: "abc", origin: second) != nil, "Identical replacement")
        check(!storage.canUndo() && !storage.canRedo(), "Initial no-ops do not create history")
        check(storage.replaceStringWithResult(in: 3..<3, with: "a", origin: first) != nil, "Copy in first view")
        Thread.sleep(forTimeInterval: 0.35)
        check(storage.replaceStringWithResult(in: 0..<0, with: "b", origin: second) != nil, "Copy in second view")
        Thread.sleep(forTimeInterval: 0.35)
        check(storage.replaceStringWithResult(in: 1..<2, with: "a", origin: second) != nil, "Identical replacement after copies")
        check(storage.undo(origin: second), "Undo second copy")
        check(storage.string == "abca", "Second copy reverted immediately")
        check(storage.undo(origin: first), "Undo first copy")
        check(storage.string == "abc", "First copy reverted immediately")
        check(!storage.canUndo() && storage.canRedo(), "Exactly two undo groups after no-ops")
        check(storage.replaceString(in: 0..<0, with: ""), "Empty edit after undo")
        check(!storage.canUndo() && storage.canRedo(), "No-op keeps redo in real storage")
        check(storage.redo(origin: first), "Redo first copy")
        check(storage.redo(origin: second), "Redo second copy")
        check(storage.string == "babca" && !storage.canRedo(), "Redo both copies")
    }

    // Foundationの実正規表現と実KTextStorageを組み合わせた回帰試験。
    static func testSearch(_ storage: KTextStorage, observer: Observer) throws {
        func engine(_ pattern: String, replacement: String? = nil,
                    regex: Bool = true, ignoreCase: Bool = false) throws -> KSearchEngine {
            try KSearchEngine(entry: KSearchEntry(searchString: pattern, replaceString: replacement,
                                                  useRegex: regex, ignoreCase: ignoreCase))
        }

        reset(storage, to: "A👩🏽‍💻e\u{301}字\n🇯🇵Z", observer: observer)
        let hit = try engine("字", regex: false)
        check(hit.search(in: storage, anchorRange: 0..<0, direction: .forward) == 3..<4,
              "Forward search after extended graphemes")
        check(hit.search(in: storage, anchorRange: storage.count..<storage.count, direction: .backward) == 3..<4,
              "Backward search after extended graphemes")
        check(hit.allMatches(in: storage, range: 0..<storage.count) == [3..<4],
              "Indexed match list")
        check(hit.containsMatch(in: storage, range: 3..<4), "Exact match within subrange")
        check(!hit.containsMatch(in: storage, range: 0..<3), "No match outside subrange")
        check(hit.allMatches(in: storage, range: -1..<0) == nil, "Invalid search range")

        // SwiftのCharacterの実装差によらず、文書内の実座標を返す。
        let prefix = "क्" + "ष" + "👩‍💻"
        let prefixCount = try KIndexedString(prefix).count
        reset(storage, to: prefix + "Z", observer: observer)
        let z = try engine("z", regex: false, ignoreCase: true)
        check(z.allMatches(in: storage, range: 0..<storage.count) == [prefixCount..<(prefixCount + 1)],
              "Unicode version independent coordinate")

        // 内部で一致しても別の書記素に拡張せず、次の選択可能な一致を返す。
        reset(storage, to: "e\u{301}\n\u{301}x", observer: observer)
        let mark = try engine("\u{301}", replacement: "", regex: false)
        check(mark.search(in: storage, anchorRange: 0..<0, direction: .forward) == 2..<3,
              "Skip partial-cluster match, find next full cluster")
        check(mark.search(in: storage, anchorRange: 2..<2, direction: .backward) == nil,
              "Partial-cluster match is not selectable")
        check(mark.allMatches(in: storage, range: 0..<storage.count) == [2..<3], "Full-cluster matches only")
        guard let partial = mark.replaceAll(in: storage, range: 0..<1) else {
            preconditionFailure("Partial replacement")
        }
        check(partial.count == 1 && sameBytes(partial.string, "e"), "Regex preserves partial-match replacement")
        guard let edit = storage.replaceStringWithResult(in: 0..<1, with: partial.string,
                                                          origin: ObjectIdentifier(observer)) else {
            preconditionFailure("Apply partial replacement")
        }
        check(edit.coordinates.insertedRange == 0..<1, "Replacement selection")
        try verify(storage, source: "e\n\u{301}x")
        check(storage.undo(), "Undo search replacement")
        try verify(storage, source: "e\u{301}\n\u{301}x")

        reset(storage, to: "😀x😀x", observer: observer)
        let zero = try engine("(?=x)")
        check(zero.allMatches(in: storage, range: 0..<storage.count) == [1..<1, 3..<3],
              "Zero-width match coordinates")
        check(zero.searchAdvancingIfNeeded(in: storage, anchorRange: 1..<1, direction: .forward) == 3..<3,
              "Advance past zero-width match")

        // 置換対象のスライスはlibkindstringから直接取得し、境界が変化した場合も検証。
        reset(storage, to: "👩💻A12Z", observer: observer)
        let group = try engine("([A-Z])([0-9]+)", replacement: "$2$1")
        guard let result = group.replaceAll(in: storage, range: 2..<5) else {
            preconditionFailure("Capture replacement")
        }
        check(result.count == 1 && result.string == "12A", "Capture replacement in indexed subrange")
        check(storage.replaceString(in: 2..<5, with: result.string), "Apply capture replacement")
        try verify(storage, source: "👩💻12AZ")
        let join = try engine("💻", replacement: "\u{200D}💻", regex: false)
        guard let joined = join.replaceAll(in: storage, range: 1..<2),
              let joinedEdit = storage.replaceStringWithResult(in: 1..<2, with: joined.string,
                                                               origin: ObjectIdentifier(observer)) else {
            preconditionFailure("Joined emoji replacement")
        }
        check(joined.count == 1 && joinedEdit.coordinates.insertedRange == 0..<1,
              "Replacement merges surrounding clusters")
        try verify(storage, source: "👩‍💻12AZ")
    }

    static func testInputText(_ storage: KTextStorage, observer: Observer) throws {
        reset(storage, to: "A😀e\u{301}Z", observer: observer)
        check(storage.utf16Range(for: 1..<3) == 1..<5, "IME selection after non-BMP")
        check(KInputTextContext.checkedRange(NSRange(location: NSNotFound, length: 0)) == nil,
              "NSNotFound is not a document range")
        check(KInputTextContext.checkedRange(NSRange(location: Int.max - 1, length: 2)) == nil,
              "Reject overflowing NSRange")

        guard let plain = KInputTextContext(storage: storage) else {
            preconditionFailure("Plain input coordinates")
        }
        check(plain.length == 6 && plain.markedRange == nil, "Plain UTF-16 length")
        check(plain.virtualOffset(atDocumentIndex: 2) == 3, "Coordinate from original layout")
        check(plain.documentIndex(atVirtualOffset: 2) == 2, "Point inside surrogate rounds to valid boundary")
        let expanded = plain.attributedSubstring(for: 2..<4)
        check(expanded?.actualRange == 1..<5 &&
              expanded.map { sameBytes($0.text.string, "😀e\u{301}") } == true,
              "Substring expands to complete graphemes")
        let clipped = plain.attributedSubstring(for: 5..<100)
        check(clipped?.actualRange == 5..<6 && clipped?.text.string == "Z", "Substring clipped at EOF")
        check(plain.attributedSubstring(for: 7..<8) == nil, "Reject out-of-bounds substring")
        check(plain.replacement(for: 2..<3, with: NSAttributedString(string: "X")) == nil,
              "Reject splitting surrogate pair")

        guard let combining = plain.replacement(for: 4..<5, with: NSAttributedString(string: "")),
              let insertion = plain.replacement(for: 4..<4, with: NSAttributedString(string: "X")) else {
            preconditionFailure("Scalar replacement in grapheme")
        }
        check(combining.range == 2..<3 && combining.text.string == "e" && combining.caretByteOffset == 1,
              "Retain base scalar when deleting combining mark")
        check(insertion.range == 2..<3 && sameBytes(insertion.text.string, "eX\u{301}") &&
              insertion.caretByteOffset == 2, "Retain suffix when inserting inside grapheme")

        let key = NSAttributedString.Key("ime-test")
        let mark = NSAttributedString(string: "日本😀", attributes: [key: "marked"])
        guard let virtual = KInputTextContext(storage: storage, replacementRange: 2..<3, markedText: mark) else {
            preconditionFailure("Marked input coordinates")
        }
        check(virtual.length == 8 && virtual.markedRange == 3..<7, "Marked range is absolute UTF-16")
        check(virtual.virtualOffset(atDocumentIndex: 3) == 7, "Suffix shifted by UTF-16 delta")
        check(virtual.documentIndex(atVirtualOffset: 5) == 2, "Marked caret anchored to document")
        check(virtual.documentIndex(atVirtualOffset: 7) == 3, "Suffix mapped back to document")
        let surrounding = virtual.attributedSubstring(for: 1..<8)
        check(surrounding?.actualRange == 1..<8 && surrounding?.text.string == "😀日本😀Z",
              "Substring includes marked text and real suffix")
        check(surrounding?.text.attribute(key, at: 2, effectiveRange: nil) as? String == "marked",
              "Preserve marked attributes")
        let markedPart = virtual.attributedSubstring(for: 4..<6)
        check(markedPart?.actualRange == 4..<7 && markedPart?.text.string == "本😀",
              "Substring rounds inside marked emoji")

        guard let partial = virtual.replacement(for: 4..<5, with: NSAttributedString(string: "語")),
              let spanning = virtual.replacement(for: 1..<4, with: NSAttributedString(string: "X")),
              let suffix = virtual.replacement(for: 7..<8, with: NSAttributedString(string: "Q")),
              let whole = virtual.replacement(for: 3..<7, with: NSAttributedString(string: "漢")) else {
            preconditionFailure("Explicit virtual replacement")
        }
        check(partial.range == 2..<3 && partial.text.string == "日語😀" &&
              partial.insertedUTF16Range == 1..<2 && partial.caretByteOffset == 6,
              "Partial marked replacement preserves surrounding marked text")
        check(spanning.range == 1..<3 && spanning.text.string == "X本😀", "Replacement spanning real and marked text")
        check(suffix.range == 2..<4 && suffix.text.string == "日本😀Q", "Disjoint commit preserves marked text")
        check(whole.range == 2..<3 && whole.text.string == "漢", "Whole marked commit")
        check(virtual.replacement(for: 6..<7, with: NSAttributedString(string: "")) == nil,
              "Reject splitting surrogate in marked text")
        check(storage.replaceString(in: partial.range, with: partial.text.string), "Apply marked replacement")
        try verify(storage, source: "A😀日語😀Z")
        check(storage.undo(), "Undo marked replacement")
        try verify(storage, source: "A😀e\u{301}Z")

        // 挿入点型の変換は、実範囲が空のまま仮想文書の長さだけ変化する。
        guard let pending = KInputTextContext(storage: storage, replacementRange: 2..<2,
                                               markedText: NSAttributedString(string: "字😀")),
              let commit = pending.replacement(for: 3..<6, with: NSAttributedString(string: "仮")) else {
            preconditionFailure("Insertion composition")
        }
        check(pending.markedRange == 3..<6 && pending.virtualOffset(atDocumentIndex: 3) == 8,
              "Virtual insertion offsets")
        check(commit.range == 2..<2 && commit.text.string == "仮", "Commit into real empty range")
        check(storage.replaceString(in: commit.range, with: commit.text.string), "Apply insertion composition")
        try verify(storage, source: "A😀仮e\u{301}Z")
    }

    // 主フォント変更・サイズ変更・設定再読込を通じてカスケードを検証する。
    static func testFontCascade() {
        let prefs = KPreference.shared
        defer { prefs.fontCascade = "?" }
        let storage = KTextStorage()
        let original = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)

        func cascadeNames(_ font: NSFont) -> [String] {
            let value = CTFontCopyAttribute(font as CTFont, kCTFontCascadeListAttribute)
            let descriptors = value as? [CTFontDescriptor] ?? []
            return descriptors.compactMap {
                CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String
            }
        }

        for setting in ["?", "", "Ganpi-Nonexistent-Fallback-Font"] {
            prefs.fontCascade = setting
            storage.baseFont = original
            check(storage.baseFont === original, "Unconfigured or invalid cascade preserves primary font")
        }

        guard let fallback = NSFont(name: "HiraginoSans-W3", size: 14) else {
            print("Font cascade test skipped: HiraginoSans-W3 unavailable.")
            return
        }

        let name = fallback.fontName
        prefs.fontCascade = "Ganpi-Nonexistent-Fallback-Font, \(name), \(name)"
        storage.baseFont = original
        check(storage.baseFont.fontName == original.fontName, "Cascade preserves primary font face")
        check(cascadeNames(storage.baseFont) == [name], "Cascade skips invalid and duplicate names")

        // 本文と無着色の計測用属性文字列の双方に同じカスケードを反映する。
        storage.string = "A日本語B"
        for withoutColors in [false, true] {
            let attributed = storage.attributedString(for: 0..<storage.count,
                                                      withoutColors: withoutColors)!
            let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as! NSFont
            check(cascadeNames(font) == [name], "Text attributes retain the cascade")
        }

        storage.fontSize = 18
        check(storage.fontSize == 18, "Font size changes")
        check(cascadeNames(storage.baseFont) == [name], "Font size change reapplies cascade")

        if let another = NSFont(name: "Menlo-Regular", size: 18) {
            // 優先候補の順序を保ち、主フォントと重なる候補を除外する。
            prefs.fontCascade = "\(name), \(another.fontName)"
            storage.baseFont = original
            check(cascadeNames(storage.baseFont) == [name, another.fontName],
                  "Multiple fallback fonts preserve input order")
            storage.baseFont = another
            check(storage.baseFont.fontName == another.fontName, "Primary font change")
            check(cascadeNames(storage.baseFont) == [name], "Primary font change reapplies cascade")
        }

        prefs.fontCascade = name
        storage.loadPreferences()
        check(cascadeNames(storage.baseFont) == [name], "Preference reload reapplies cascade")

        prefs.fontCascade = "?"
        storage.loadPreferences()
        check(cascadeNames(storage.baseFont) == cascadeNames(prefs.font(.parserFont)),
              "Preference reload clears custom cascade")
    }

    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "Ganpi-stage4b-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        testFontCascade()
        let storage = KTextStorage(undoBlobDirectory: directory)
        let observer = Observer()
        storage.addObserver(observer) { [weak observer] note in
            if case .textChanged(let info) = note { observer?.infos.append(info) }
        }

        try testEdit(storage, observer: observer, source: "a", range: 1..<1,
                     replacement: "\u{301}", expectedOld: 0..<1, expectedNew: 0..<1)
        try testEdit(storage, observer: observer, source: "\rXY\n", range: 1..<3,
                     replacement: "", expectedOld: 0..<4, expectedNew: 0..<1)
        check(delegate.deleteBuffer == "XY", "Delete buffer uses requested range, not expanded range")
        try testEdit(storage, observer: observer, source: "\r\n", range: 0..<1, replacement: "\n")
        try testEdit(storage, observer: observer, source: "👩💻", range: 1..<1, replacement: "\u{200D}")
        try testEdit(storage, observer: observer, source: "🇯🇵🇺🇸🇫", range: 0..<0, replacement: "🇨")
        try testEdit(storage, observer: observer, source: "日本語\0\n", range: 1..<3, replacement: "か\u{3099}")
        try testEdit(storage, observer: observer, source: "", range: 0..<0, replacement: "")
        try testEdit(storage, observer: observer, source: "", range: 0..<0, replacement: "x\n")

        reset(storage, to: "a日", observer: observer)
        check(storage.swapAdjacentCharacters(at: 0), "Swap")
        try verify(storage, source: "日a")
        check(storage.undo(), "Undo swap")
        try verify(storage, source: "a日")
        check(storage.insertCharacter("b", at: 0), "Insert Character")
        check(storage.insertString("X", at: 1), "Insert String")
        check(storage.deleteCharacters(in: 1..<2), "Delete")
        try verify(storage, source: "ba日")

        // 指定範囲の比較はバイト完全一致、TextRangeRefは正規化等価。
        reset(storage, to: "é e\u{301} ab_12 ++\r\n\nあいう", observer: observer)
        check(storage.compare(0..<1, with: "e\u{301}") == 1, "Byte comparison")
        check(storage.equals(0..<1, 2..<3), "Canonical equivalence")
        check(storage.hash(of: 0..<1) == storage.hash(of: 2..<3), "Canonical hash")
        check(storage.find("ab_12", in: 0..<storage.count, direction: .forward) == 4..<9, "Find")
        check(storage.asciiIdentifierRange(at: 5) == 4..<9, "ASCII identifier")
        check(storage.asciiSymbolClusterRange(at: 10) == 10..<12, "ASCII symbols")
        check(storage.scan(in: 0..<storage.count, targets: [FC.lf], escape: nil)?.index == 13, "Scan genuine LF")
        check(storage.skip(in: 4..<storage.count, allowed: Array("ab_12".utf8),
                           includeNonASCII: false, direction: .forward) == 4..<9, "Skip")
        check(storage.japaneseClusterRange(at: 15) == 14..<17, "Japanese run")
        check(storage.scan(in: 0..<storage.count, targets: [0xFF], escape: nil) == nil, "Invalid target")

        reset(storage, to: "alpha beta cl日ss alpha\r\nword", observer: observer)
        let snapshot = storage.completionSnapshot()
        let expectedCatalog = ["alpha", "beta", "word"].map { Array($0.utf8) }
        check(snapshot.defaultCatalog(minWordLength: 2, maxWordLength: 20) == expectedCatalog, "Completion")
        reset(storage, to: "new", observer: observer)
        check(snapshot.defaultCatalog(minWordLength: 2, maxWordLength: 20) == expectedCatalog,
              "Snapshot isolated from subsequent edits")
        check(storage.completionSnapshot().defaultCatalog(minWordLength: 2, maxWordLength: 20)
              == [Array("new".utf8)], "New snapshot")

        // tab→spaceによりSwiftの再分割結果が変化してもCの文字座標で属性を与える。
        let drawSource = "X\t\u{301}é👩🏽‍💻Z"
        reset(storage, to: drawSource, observer: observer)
        let key = NSAttributedString.Key("stage4b-test")
        storage.parser.spans = [
            .init(range: 2..<3, attributes: [key: "mark"]),
            .init(range: 5..<6, attributes: [key: "last"])
        ]
        let attr = storage.attributedString(for: 0..<storage.count, tabWidth: nil, withoutColors: false)!
        let drawReference = try KIndexedString(drawSource)
        check(sameBytes(attr.string, "X \u{301}é👩🏽‍💻Z"), "Rendered UTF-8")
        check(attr.length == drawSource.utf16.count, "Rendered UTF-16 length")
        check(attr.attribute(key, at: 2, effectiveRange: nil) as? String == "mark", "Mark attribute")
        let lastOffset = try drawReference.string(in: 0..<5).utf16.count
        check(attr.attribute(key, at: lastOffset, effectiveRange: nil) as? String == "last", "Emoji boundary attribute")
        storage.parser.spans = []

        // 境界の内部に入力位置が入る代表例。入力された部分と実変更範囲を分ける。
        let combining = try KIndexedString("a")
        let combiningEdit = try combining.replace(in: 1..<1, with: "\u{301}").coordinates
        check(combiningEdit.insertedRange == 0..<1 && combiningEdit.caretAfterEdit == 1,
              "Combining insertion does not advance beyond the cluster")
        check(combiningEdit.adjustedSelection(0..<1) == 0..<1,
              "Passive selection retains the merged preceding character")
        let plain = try KIndexedString("ab")
        let plainEdit = try plain.replace(in: 1..<1, with: "X").coordinates
        check(plainEdit.insertedRange == 1..<2 && plainEdit.caretAfterEdit == 2, "Ordinary insertion")
        check(plainEdit.adjustedSelection(0..<1) == 0..<1, "Selection before insert")
        check(plainEdit.adjustedSelection(1..<2) == 2..<3, "Selection after insert")
        let crlf = try KIndexedString("\rX\n")
        let crlfEdit = try crlf.replace(in: 1..<2, with: "").coordinates
        check(crlfEdit.insertedRange == 1..<1 && crlfEdit.caretAfterEdit == 1,
              "Deletion joins CRLF, caret on valid boundary")
        check(crlfEdit.adjustedSelection(0..<1) == 0..<1, "Selection before merged deletion")
        check(crlfEdit.adjustedSelection(2..<3) == 0..<1, "Selection after merged deletion")
        check(crlfEdit.adjustedSelection(1..<2) == 1..<1, "Deleted selection collapses")
        try testEdit(storage, observer: observer, source: String(repeating: "🇦", count: 33),
                     range: 0..<0, replacement: "🇧")
        try testEdit(storage, observer: observer, source: "字", range: 0..<0, replacement: "\u{600}")

        // 同一ビュー内のドラッグ移動：右移動、左移動、結合文字の移動。
        try testCompositeEdit(storage, observer: observer, source: "abcde", range: 1..<5,
                              replacement: "debc", bytes: 2..<4, target: "adebc",
                              expectedSelection: 3..<5)
        try testCompositeEdit(storage, observer: observer, source: "abcde", range: 1..<5,
                              replacement: "debc", bytes: 0..<2, target: "adebc",
                              expectedSelection: 1..<3)
        try testCompositeEdit(storage, observer: observer, source: "\u{301}aX", range: 0..<2,
                              replacement: "a\u{301}", bytes: 1..<3, target: "a\u{301}X",
                              expectedSelection: 0..<1)
        // 結合文字と隣接文字の交換：中間のバイト位置が一つの書記素に含まれる。
        try testCompositeEdit(storage, observer: observer, source: "\u{301}a", range: 0..<2,
                              replacement: "a\u{301}", bytes: 1..<1, target: "a\u{301}",
                              expectedSelection: 1..<1)
        // ZWJで結合された絵文字の内部へ移動後の部分範囲が入る。
        try testCompositeEdit(storage, observer: observer, source: "👩💻\n\u{200D}", range: 1..<4,
                              replacement: "\u{200D}💻\n", bytes: 0..<3,
                              target: "👩\u{200D}💻\n", expectedSelection: 0..<1)

        // 段落移動/複製では新たに挿入したLFがCRと結合しても、
        // 選択範囲は移動/複製対象のUTF-8を覆う書記素から求める。
        try testCompositeEdit(storage, observer: observer, source: "A\nB\r", range: 0..<4,
                              replacement: "B\r\nA", bytes: 0..<2,
                              target: "B\r\nA", expectedSelection: 0..<2)
        try testCompositeEdit(storage, observer: observer, source: "A\nB\r", range: 0..<4,
                              replacement: "B\r\nA", bytes: 3..<4,
                              target: "B\r\nA", expectedSelection: 2..<3)
        try testCompositeEdit(storage, observer: observer, source: "B\r", range: 2..<2,
                              replacement: "\nB\r", bytes: 1..<3,
                              target: "B\r\nB\r", expectedSelection: 2..<4)
        try testCompositeEdit(storage, observer: observer, source: "a\n", range: 2..<2,
                              replacement: "\n", bytes: 1..<1,
                              target: "a\n\n", expectedSelection: 3..<3)
        try testCompositeEdit(storage, observer: observer, source: "a\n\u{301}", range: 0..<3,
                              replacement: "a\u{301}", bytes: 0..<3,
                              target: "a\u{301}", expectedSelection: 0..<1)
        try testEdit(storage, observer: observer, source: "\u{301}a\n字", range: 0..<4,
                     replacement: "    \u{301}a\n    字")
        try testSharedUndo(storage, observer: observer)
        try testNoOpUndo(storage, observer: observer)
        try testSearch(storage, observer: observer)
        try testInputText(storage, observer: observer)

        // ランダムな編集位置を使って、毎回全文再分割した結果との一致とUndo/Redoを検証。
        var rng: UInt64 = 0x4B01
        func random(_ limit: Int) -> Int {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Int((rng >> 32) % UInt64(limit))
        }
        let atoms = ["a", "あ", "漢", "\n", "\r", "\r\n", "\0", "\t", "\u{301}",
                     "\u{200D}", "👩", "💻", "🇦", "🇧", "🇨", "क्", "ष", "é", "e\u{301}"]
        for _ in 0..<240 {
            let source = (0..<random(18)).map { _ in atoms[random(atoms.count)] }.joined()
            let indexed = try KIndexedString(source)
            let lower = random(indexed.count + 1)
            let upper = lower + random(indexed.count - lower + 1)
            let replacement = (0..<random(6)).map { _ in atoms[random(atoms.count)] }.joined()
            try testEdit(storage, observer: observer, source: source,
                         range: lower..<upper, replacement: replacement)
        }
        print("All Stage 6c indexed storage regression tests passed. (\(checks) checks)")
    }
}
