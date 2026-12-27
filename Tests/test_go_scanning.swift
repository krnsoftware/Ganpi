// Goパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserGoLegacyに変更してコンパイルする。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var characterSlice: ArraySlice<Character> { get }
    subscript(_ range: Range<Int>) -> ArraySlice<Character>? { get } // 旧パーサー比較用
    subscript(_ index: Int) -> Character? { get }
    func stringIfValid(in range: Range<Int>) -> String?
    func completionSnapshot() -> KCompletionSnapshot
    var skeletonString: KSkeletonString { get } // 旧パーサーとの比較試験にのみ使用。
    var hardLineCount: Int { get }
    func string(in range: Range<Int>) -> String
    func lineIndex(at characterIndex: Int) -> Int
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int>
    func lineRange(contains range: Range<Int>) -> Range<Int>
    func ascii(at index: Int) -> UInt8?
    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>?
    func compare(_ range: Range<Int>, with string: String) -> Int?
    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)?
    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool, direction: KDirection) -> Range<Int>?
}

final class KTextStorage: KTextStorageReadable {
    private var _characters: [Character] = []
    let skeletonString = KSkeletonString()

    var count: Int { _characters.count }
    var characterSlice: ArraySlice<Character> { _characters[...] }
    var newlineIndices: [Int] { _characters.indices.filter { _characters[$0] == "\n" } }
    var hardLineCount: Int { newlineIndices.count + 1 }

    init(_ string: String) {
        replace(in: 0..<0, with: string)
    }

    func replace(in range: Range<Int>, with string: String) {
        let characters = Array(string)
        _characters.replaceSubrange(range, with: characters)
        skeletonString.replaceCharacters(range, with: characters)
    }

    subscript(_ range: Range<Int>) -> ArraySlice<Character>? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return _characters[range]
    }

    subscript(_ index: Int) -> Character? {
        guard index >= 0, index < count else { return nil }
        return _characters[index]
    }

    func stringIfValid(in range: Range<Int>) -> String? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return string(in: range)
    }

    func completionSnapshot() -> KCompletionSnapshot {
        KCompletionSnapshot(characters: characterSlice)
    }

    func string(in range: Range<Int>) -> String {
        String(_characters[range.clamped(to: 0..<count)])
    }

    func lineIndex(at characterIndex: Int) -> Int {
        newlineIndices.filter { $0 < characterIndex }.count
    }

    func lineRange(atLineIndex lineIndex: Int) -> Range<Int> {
        let newlines = newlineIndices
        let start = lineIndex == 0 ? 0 : newlines[lineIndex - 1] + 1
        let end = lineIndex < newlines.count ? newlines[lineIndex] : count
        return start..<end
    }

    func lineRange(contains range: Range<Int>) -> Range<Int> {
        let last = range.isEmpty ? range.lowerBound : range.upperBound - 1
        let firstLine = lineIndex(at: range.lowerBound)
        let lastLine = lineIndex(at: last)
        return lineRange(atLineIndex: firstLine).lowerBound..<lineRange(atLineIndex: lastLine).upperBound
    }
}

enum KSyntaxType { case go }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case `class`, method }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["_", "any", "append", "bool", "break", "byte", "cap", "case", "chan", "clear", "close", "comparable", "complex", "complex128", "complex64", "const", "continue", "copy", "default", "defer", "delete", "else", "error", "fallthrough", "false", "float32", "float64", "for", "func", "go", "goto", "if", "imag", "import", "int", "int16", "int32", "int64", "int8", "interface", "iota", "len", "make", "map", "max", "min", "new", "nil", "package", "panic", "print", "println", "range", "real", "recover", "return", "rune", "select", "string", "struct", "switch", "true", "type", "uint", "uint16", "uint32", "uint64", "uint8", "uintptr", "var"].map { Array($0.utf8) }
    private var _dirtyLineRange: Range<Int>?
    private var _lastHardLineCount = 0
    private var _pendingLineDelta = 0
    private var _pendingSpliceIndex = 0

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
    var completionNeedsOriginalCharacters: Bool { false }
    func completionPrefixBytes(in range: Range<Int>) -> [UInt8]? {
        guard range.lowerBound >= 0, range.upperBound <= storage.count else { return nil }
        return KCompletionSnapshot.prefixBytes(storage.string(in: range), characterCount: range.count)
    }
    // 旧パーサーとの比較にのみ旧シグネチャを残す。
    func buildCompletionCatalog(bytes: [UInt8], minWordLength: Int, maxWordLength: Int,
                                originalCharacters: ArraySlice<Character>?) -> [[UInt8]] { [] }
    func buildCompletionCatalog(snapshot: KCompletionSnapshot, minWordLength: Int, maxWordLength: Int) -> [[UInt8]] {
        snapshot.defaultCatalog(minWordLength: minWordLength, maxWordLength: maxWordLength)
    }
    func ensureUpToDate(for range: Range<Int>) {}
    func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] { [] }
    func outline(in range: Range<Int>?) -> [KOutlineItem] { [] }
    func wordRange(at index: Int) -> Range<Int>? { nil }
    func currentContext(at index: Int) -> (outer: String?, inner: String?) { (nil, nil) }
    func makeSpan(range: Range<Int>, role: KFunctionalColor) -> KAttributedSpan {
        KAttributedSpan(range: range, role: role)
    }

    func noteEdit(oldRange: Range<Int>, newCount: Int) {
        let currentLineCount = storage.hardLineCount
        if _lastHardLineCount == 0 {
            _lastHardLineCount = currentLineCount
            _dirtyLineRange = 0..<currentLineCount
            return
        }

        let oldLineCount = _lastHardLineCount
        _lastHardLineCount = currentLineCount

        let clamped = min(oldRange.lowerBound, storage.count)
        let editedLine = storage.lineIndex(at: clamped)
        if currentLineCount != oldLineCount {
            _pendingLineDelta = currentLineCount - oldLineCount
            let lineRange = storage.lineRange(atLineIndex: min(editedLine, max(0, currentLineCount - 1)))
            let spliceIndex = clamped == lineRange.lowerBound ? editedLine : editedLine + 1
            _pendingSpliceIndex = max(0, min(spliceIndex, oldLineCount))
        }
        let fromLine = max(0, min(editedLine, currentLineCount - 1))
        let toLine = min(currentLineCount, fromLine + 1)
        if let existing = _dirtyLineRange {
            _dirtyLineRange = min(existing.lowerBound, fromLine)..<max(existing.upperBound, toLine)
        } else {
            _dirtyLineRange = fromLine..<toLine
        }
    }

    func consumeRescanPlan(for range: Range<Int>) -> (startLine: Int, minLine: Int, spliceIndex: Int, lineDelta: Int) {
        let clamped = min(range.lowerBound, storage.count)
        let requestedLine = storage.lineIndex(at: clamped)
        var startLine = max(0, requestedLine - 1)
        var minLine = requestedLine
        if let dirty = _dirtyLineRange {
            startLine = min(startLine, dirty.lowerBound)
            if dirty.upperBound > 0 { minLine = max(minLine, dirty.upperBound - 1) }
        }
        let lineDelta = _pendingLineDelta
        let spliceIndex = _pendingSpliceIndex
        _dirtyLineRange = nil
        _pendingLineDelta = 0
        _pendingSpliceIndex = 0
        return (startLine, minLine, spliceIndex, lineDelta)
    }

    func applyLineDelta<T>(lines: inout [T], spliceIndex: Int, lineDelta: Int, make: () -> T) {
        if lineDelta == 0 { return }
        let index = max(0, min(spliceIndex, lines.count))
        if lineDelta > 0 {
            lines.insert(contentsOf: (0..<lineDelta).map { _ in make() }, at: index)
        } else {
            let removeCount = min(-lineDelta, lines.count - index)
            if removeCount > 0 {
                lines.removeSubrange(index..<(index + removeCount))
            }
        }
    }

    @discardableResult
    func syncLineBuffer<T>(lines: inout [T], make: () -> T) -> Bool {
        let count = storage.hardLineCount
        if lines.count == count { return false }
        lines = (0..<count).map { _ in make() }
        return true
    }
}

@main
struct KGoScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("Go scanning test failed")
        }
    }

    static func spans(_ parser: KSyntaxParser) -> [KAttributedSpan] {
        var result: [KAttributedSpan] = []
        for line in 0..<parser.storage.hardLineCount {
            result += parser.attributes(in: parser.storage.lineRange(atLineIndex: line), tabWidth: 4)
        }
        return result
    }

    static func labels(_ parser: KSyntaxParser) -> [String] {
        spans(parser).map { "\($0.role.rawValue):\(parser.storage.string(in: $0.range))" }
    }

    static func checkLabels(_ parser: KSyntaxParser, _ expected: [String], _ message: String) {
        let actual = labels(parser)
        check(actual == expected, "\(message): \(actual)")
    }

    static func outlineNames(_ parser: KSyntaxParser) -> [String] {
        parser.outline(in: nil).map { parser.storage.string(in: $0.nameRange) }
    }

    static func catalog(_ parser: KSyntaxParser) -> [[UInt8]] {
        if parser is KSyntaxParserGoLegacy {
            return parser.buildCompletionCatalog(bytes: parser.storage.skeletonString.bytes,
                                                 minWordLength: 1, maxWordLength: 64,
                                                 originalCharacters: parser.storage.characterSlice)
        }
        let snapshot = parser.storage.completionSnapshot()
        return parser.buildCompletionCatalog(snapshot: snapshot, minWordLength: 1, maxWordLength: 64)
    }

    static func explicitTests() {
        let source = "package main\ntype T struct {\n X int\n}\nfunc (t *T) M() {\n s := `raw\nfunc hidden() {}\nend`\n // func fake\n _ = 0x1.fp+2i + .5e-2 + 0b10_1 + 0o77\n _ = \"a\\\"b\"\n}\nfunc F() {}"
        let p = KSyntaxParserGo(storage: KTextStorage(source))
        checkLabels(p, ["keyword:package", "keyword:type", "keyword:struct", "keyword:int", "keyword:func",
                        "string:`raw", "string:func hidden() {}", "string:end`", "comment:// func fake",
                        "keyword:_", "number:0x1.fp+2i", "number:.5e-2", "number:0b10_1", "number:0o77",
                        "keyword:_", "string:\"a\\\"b\"", "keyword:func"], "Go basic coloring, raw string and numbers")
        check(outlineNames(p) == ["T", "M", "F"], "Type, method and function outline")
        let context = p.currentContext(at: p.storage.lineRange(atLineIndex: 9).lowerBound + 4)
        check(context.outer == "T" && context.inner == ".M()", "Method receiver context")

        let grouped = KSyntaxParserGo(storage: KTextStorage("type (\n A struct {}\n B = int\n)\nfunc Foo[T any](v T) {}"))
        check(outlineNames(grouped) == ["A", "B", "Foo"], "Type group and generic function")
        let unicode = KSyntaxParserGo(storage: KTextStorage("type 日本 struct{}; func (x 日本) 実行() {}"))
        check(outlineNames(unicode) == ["日本", "実行"], "Unicode outline")
        let words = KSyntaxParserGo(storage: KTextStorage("日本語１２,αβ"))
        check(words.wordRange(at: 1) == 0..<5 && words.wordRange(at: 6) == 6..<8, "Unicode letters and decimals")
        let combining = KSyntaxParserGo(storage: KTextStorage("a\u{301}b"))
        check(combining.wordRange(at: 0) == nil && combining.wordRange(at: 1) == 1..<2, "Go identifier excludes combining marks")
        let emoji = KSyntaxParserGo(storage: KTextStorage("👩‍💻"))
        check(emoji.wordRange(at: 0) == nil, "Emoji is not a Go identifier")

        let numbers = KSyntaxParserGo(storage: KTextStorage("0b1010_001 0o755 0x1.fp+2i .5e-2 1e+ 0x日"))
        checkLabels(numbers, ["number:0b1010_001", "number:0o755", "number:0x1.fp+2i",
                              "number:.5e-2", "number:1", "number:0x"], "Genuine ASCII numeric digits")
        let fake = KSyntaxParserGo(storage: KTextStorage("m日p map"))
        checkLabels(fake, ["keyword:map"], "No placeholder keyword")
        let custom = KSyntaxParserGo(storage: KTextStorage("ganpi 日本"))
        custom.keywords = [Array("ganpi".utf8), Array("日本".utf8)]
        checkLabels(custom, ["keyword:ganpi"], "Go keyword catalog remains ASCII-only")

        let comment = KSyntaxParserGo(storage: KTextStorage("/* open\n func hidden() {}\n*/\nfunc Visible() {}"))
        checkLabels(comment, ["comment:/* open", "comment: func hidden() {}", "comment:*/", "keyword:func"], "Multiline comment")
        check(outlineNames(comment) == ["Visible"], "Comment not part of outline")
        let literal = KSyntaxParserGo(storage: KTextStorage("\"unclosed\\\nfunc Visible() {}"))
        checkLabels(literal, ["string:\"unclosed\\", "keyword:func"], "Quoted string ends at physical line")

        let completion = KSyntaxParserGo(storage: KTextStorage("alpha 日本 beta 0x1.fp+2i _name alpha"))
        check(catalog(completion).map { String(decoding: $0, as: UTF8.self) } == ["_name", "alpha", "beta"], "ASCII completion catalog")
        check(completion.completionPrefixBytes(in: 0..<5) == Array("alpha".utf8), "ASCII completion prefix")
        check(completion.completionPrefixBytes(in: 6..<8) == nil, "Unicode completion prefix")
        let crlf = KSyntaxParserGo(storage: KTextStorage("ab\r\ncd"))
        check(crlf.wordRange(at: 2) == 0..<2 && crlf.wordRange(at: 3) == 3..<5, "CRLF word boundary")
    }

    static func compareParsers(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        let a = spans(old)
        let b = spans(new)
        check(a == b, "Coloring mismatch: \(String(reflecting: source)); old: \(a), new: \(b)")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")
        check(catalog(old) == catalog(new), "Completion catalog mismatch: \(String(reflecting: source))")
        for index in 0...new.storage.count {
            check(old.wordRange(at: index) == new.wordRange(at: index),
                  "Word range mismatch: \(String(reflecting: source)), \(index)")
            let previous = old.currentContext(at: index)
            let current = new.currentContext(at: index)
            check(previous.outer == current.outer && previous.inner == current.inner,
                  "Context mismatch: \(String(reflecting: source)), \(index)")
        }
        for line in 0..<new.storage.hardLineCount {
            let range = new.storage.lineRange(atLineIndex: line)
            if range.count > 1 {
                let clipped = (range.lowerBound + 1)..<range.upperBound
                check(old.attributes(in: clipped, tabWidth: 4) == new.attributes(in: clipped, tabWidth: 4),
                      "Clipped color mismatch: \(String(reflecting: source))")
                check(old.outline(in: clipped) == new.outline(in: clipped), "Clipped outline mismatch")
            }
        }
    }

    static func editTests() {
        let prefix = String(repeating: "// filler\n", count: 127)
        let storage = KTextStorage(prefix + "type A struct {}\nfunc (a A) Run() {\n _ = `open\n body\n`\n}\nfunc Last() {}\n")
        let old = KSyntaxParserGoLegacy(storage: storage)
        let new = KSyntaxParserGo(storage: storage)
        func verify() {
            let source = storage.string(in: 0..<storage.count)
            check(spans(old) == spans(new), "Edited coloring")
            check(old.outline(in: nil) == new.outline(in: nil), "Edited structure cache")
            let fresh = KSyntaxParserGo(storage: storage)
            check(spans(new) == spans(fresh) && new.outline(in: nil) == fresh.outline(in: nil), "Fresh parser after edit")
            for line in 125..<storage.hardLineCount {
                let range = storage.lineRange(atLineIndex: line)
                let index = range.lowerBound
                let a = old.currentContext(at: index)
                let b = new.currentContext(at: index)
                let c = fresh.currentContext(at: index)
                check(a.outer == b.outer && a.inner == b.inner && b.outer == c.outer && b.inner == c.inner,
                      "Edited context: \(String(reflecting: source))")
            }
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }
        verify()
        let insert = storage.lineRange(atLineIndex: 127).lowerBound
        edit(insert..<insert, "// extra\n")
        edit(insert..<(insert + 9), "")
        let quote = storage.lineRange(atLineIndex: 129).lowerBound + 5
        edit(quote..<(quote + 1), "\"")
        edit(quote..<(quote + 1), "`")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserGoLegacy(storage: storage), KSyntaxParserGo(storage: storage), source: source)
            count += 1
        }

        // 非ASCIIの16進数字への誤一致・CRLFは別試験で確認する。
        let alphabet = ["a", "1", "_", "-", ".", "/", "*", "\"", "'", "`", "{", "}", "(", ")", ";", "\n", "日"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "func ", "type ", "func (r *T) ", "/* open\n", "`open\n", "func F() {\n  "]
        let values = ["A", "日本", "m日p", "a\u{301}", "👩‍💻", "func", "type", "struct{}", "interface{}",
                      "0x1.fp+2i", "0b10_1", "0o77", ".5e-2", "1e+", "1_000", "0x", "0b", "123abc",
                      "\"a\\\"b\"", "'日'", "`raw`", "/* c */", "// comment", "(T[P,Q])", "Foo[T any]"]
        let tails = ["", "\n", " {}", "(x int) {}", "; type X int", "\nfunc Next() {}"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in [
            "package main\ntype T struct {\n X int\n}\nfunc (t *T) M() {\n s := `raw\nfunc hidden() {}\nend`\n // func fake\n _ = 0x1.fp+2i + .5e-2 + 0b10_1 + 0o77\n _ = \"a\\\"b\"\n}\nfunc F() {}",
            "type (\n A struct {}\n B = int\n)\nfunc Foo[T any](v T) {}",
            "type 日本 struct{}; func (x 日本) 実行() {}",
            "func (r *T[P,Q]) Method() {\n _ = func() {}\n}",
            "/* open\n func hidden() {}\n*/\nfunc Visible() {}",
            "\"unclosed\\\nfunc Visible() {}",
            "var a = 0x1p-2i; var b = 0b102; var c = 0o78",
            "type T interface { M() }\nfunc F() struct { X int } { return struct{ X int }{} }",
            "var x = 1e_+2\nfunc A() {}\n", "alpha 日本 beta 0x1.fp+2i _name alpha",
            "func A() {} ; func B() {}", "\n\nfunc C() {}\n"
        ] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-7 Go parser tests passed. (\(count) differential documents)")
    }
}
