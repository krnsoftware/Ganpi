// Pythonパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserPythonLegacyに変更してコンパイルする。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var characterSlice: ArraySlice<Character> { get }
    subscript(_ range: Range<Int>) -> ArraySlice<Character>? { get }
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

enum KSyntaxType { case python }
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
    var keywords: [[UInt8]] = ["False", "None", "True", "and", "as", "assert", "async", "await", "break", "case", "class", "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "match", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"].map { Array($0.utf8) }
    private var _dirtyLineRange: Range<Int>?
    private var _lastHardLineCount = 0
    private var _pendingLineDelta = 0
    private var _pendingSpliceIndex = 0

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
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
struct KPythonScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("Python scanning test failed")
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

    static func explicitTests() {
        let structure = KSyntaxParserPython(storage: KTextStorage("class A:\n    async def f(self):\n        return 0x1f + 0b10_1 + 0o77 + .5e-2 + 1. + 2j\n# note"))
        checkLabels(structure, ["keyword:class", "keyword:async", "keyword:def", "keyword:return", "number:0x1f",
                               "number:0b10_1", "number:0o77", "number:.5e-2", "number:1.", "number:2j", "comment:# note"],
                    "Class, async method, numbers and comment")
        let outline = structure.outline(in: nil)
        check(outlineNames(structure) == ["A", "f"], "Class and async method outline")
        check(outline.map { $0.kind } == [.class, .method] && outline.map { $0.level } == [0, 1], "Outline kinds and indent")
        let context = structure.currentContext(at: structure.storage.lineRange(atLineIndex: 2).upperBound - 1)
        check(context.outer == "A" && context.inner == "f", "Class and method context")

        let triple = KSyntaxParserPython(storage: KTextStorage("doc = \"\"\"open\nclass Hidden:\nend\"\"\"\nclass Visible:\n\tdef Run(self):\n\t\tpass"))
        checkLabels(triple, ["string:\"\"\"open", "string:class Hidden:", "string:end\"\"\"",
                            "keyword:class", "keyword:def", "keyword:pass"], "Triple quote line state")
        check(outlineNames(triple) == ["Visible", "Run"], "Triple quote hides declarations")
        check(triple.outline(in: nil).map { $0.level } == [0, 1], "Tab indentation")
        let tripleContext = triple.currentContext(at: triple.storage.count)
        check(tripleContext.outer == "Visible" && tripleContext.inner == "Run", "Context after triple quote")

        let strings = KSyntaxParserPython(storage: KTextStorage("r\"path\\file\" fr\"{x}\" b'bytes' \"a\\\"b\" # comment"))
        checkLabels(strings, ["string:r\"path\\file\"", "string:fr\"{x}\"", "string:b'bytes'",
                              "string:\"a\\\"b\"", "comment:# comment"], "Prefixes and escapes")
        let escapedTriple = KSyntaxParserPython(storage: KTextStorage("'''start\n\\''' still open\nend''' + 1"))
        checkLabels(escapedTriple, ["string:'''start", "string:\\''' still open", "string:end'''", "number:1"],
                    "Escaped triple delimiter")
        let overlap = KSyntaxParserPython(storage: KTextStorage("'''start\n\\'''' + 2"))
        checkLabels(overlap, ["string:'''start", "string:\\''''", "number:2"], "Overlapping triple delimiter")
        let rawTriple = KSyntaxParserPython(storage: KTextStorage("r'''start\n\\''' + 1"))
        checkLabels(rawTriple, ["string:r'''start", "string:\\'''", "number:1"], "Legacy raw triple behavior")
        let unterminated = KSyntaxParserPython(storage: KTextStorage("\"unfinished\\\nreturn True"))
        checkLabels(unterminated, ["string:\"unfinished\\", "keyword:return", "keyword:True"], "Single quote state does not continue")

        let numbers = KSyntaxParserPython(storage: KTextStorage("0x日 0xA_F 0o7_1 0B10 1e_ 1e+ 2. 2j .5J"))
        checkLabels(numbers, ["number:0x", "number:0xA_F", "number:0o7_1", "number:0B10", "number:1e_",
                              "number:1", "number:2.", "number:2j", "number:.5"], "Real ASCII digits and legacy number rules")
        let fake = KSyntaxParserPython(storage: KTextStorage("cl日ss Fake:\naw日it c日se class await case"))
        checkLabels(fake, ["keyword:class", "keyword:await", "keyword:case"], "No placeholder keyword")
        check(outlineNames(fake).isEmpty, "No fake declaration")

        let unicode = KSyntaxParserPython(storage: KTextStorage("class 日本:\n    def 実行(self):\n        return True"))
        check(outlineNames(unicode) == ["日本", "実行"], "Unicode outline")
        let unicodeContext = unicode.currentContext(at: unicode.storage.count)
        check(unicodeContext.outer == "日本" && unicodeContext.inner == "実行", "Unicode context")
        let custom = KSyntaxParserPython(storage: KTextStorage("日本 aa日"))
        custom.keywords = [Array("aaa".utf8), Array("日本".utf8)]
        checkLabels(custom, ["keyword:日本"], "Exact UTF-8 custom keyword")

        let words = KSyntaxParserPython(storage: KTextStorage("日本_2 123 a\r\nb"))
        check(words.wordRange(at: 2) == 0..<4, "Unicode identifier")
        check(words.wordRange(at: 6) == nil, "Digit-start word")
        check(words.wordRange(at: 10) == 9..<10 && words.wordRange(at: 11) == 11..<12, "CRLF separates words")
    }

    static func compareParsers(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        let a = spans(old)
        let b = spans(new)
        check(a == b, "Coloring mismatch: \(String(reflecting: source)); old: \(a), new: \(b)")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")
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
        let storage = KTextStorage("class A:\n    def Run(self):\n        doc = \"\"\"open\nclass Hidden:\nend\"\"\"\n        return 1\nclass Last:\n    pass")
        let old = KSyntaxParserPythonLegacy(storage: storage)
        let new = KSyntaxParserPython(storage: storage)
        func verify() {
            compareParsers(old, new, source: storage.string(in: 0..<storage.count))
            let fresh = KSyntaxParserPython(storage: storage)
            check(spans(new) == spans(fresh) && new.outline(in: nil) == fresh.outline(in: nil), "Fresh parser after edit")
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }
        verify()
        let insert = storage.lineRange(atLineIndex: 1).lowerBound
        edit(insert..<insert, "    # extra\n")
        edit(insert..<(insert + 12), "")
        let opening = storage.lineRange(atLineIndex: 2).lowerBound + 14
        edit(opening..<(opening + 1), "'")
        edit(opening..<(opening + 1), "\"")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserPythonLegacy(storage: storage), KSyntaxParserPython(storage: storage), source: source)
            count += 1
        }

        // 非ASCII誤認・CRLF・Unicodeの独自キーワードは別試験で確認する。
        let alphabet = ["a", "1", "_", ".", " ", "\t", "r", "f", "'", "\"", "\\", "#", "+", "-", "\n", "e"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "class A:\n    ", "def F():\n\t", "async ", "x = \"\"\"open\n",
                        "x = '''open\n", "r\"\"\"open\n", "fr'''open\n",
                        "@decorator\n", "def "]
        let values = ["A", "return True", "class C:", "def F():", "async def Run():", "class 日本:",
                      "def 実行():", "0xA_F", "0b10_1", "0o77", ".5e-2", "1e+", "1e_", "1j", "1.",
                      "0x", "0b", "0o", "r\"a\\\"b\"", "fr\"{x}\"", "b'abc'", "\"a\\\"b\"",
                      "'日'", "'''", "\"\"\"", "\\'''", "\\''''", "\\\"\"\"", "# comment", "    pass"]
        let tails = ["", "\n", " + 1", "\n    return None", "\n\"\"\"\nclass Next:", "\n'''\ndef Next():"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in ["", "\n", "class A:\n    async def f(self):\n        return True",
                       "class 日本:\n    def 実行(self):\n        return True",
                       "doc = \"\"\"open\nclass Hidden:\nend\"\"\"\nclass Visible:\n\tdef Run(self):\n\t\tpass",
                       "'''start\n\\''' still open\nend''' + 1",
                       "'''start\n\\'''' + 2", "r'''start\n\\''' + 1",
                       "\"unfinished\\\nreturn True", "async   def Foo(x):\n    pass\n",
                       "class C:\n  \tdef A(self):\n\t\treturn 1j", "def 123():\n    pass", "# def Fake():"] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-9 Python parser tests passed. (\(count) differential documents)")
    }
}
