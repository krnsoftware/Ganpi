// CSSパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserCssLegacyに変更してコンパイルする。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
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

enum KSyntaxType { case css }
enum KFunctionalColor: String, Equatable { case keyword, variable, string, number, comment }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case module, `class` }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["@charset", "@color-profile", "@container", "@counter-style", "@custom-media", "@document", "@font-face", "@font-feature-values", "@import", "@keyframes", "@layer", "@media", "@namespace", "@page", "@property", "@scope", "@starting-style", "@supports", "and", "from", "important", "not", "only", "or", "to"].map { Array($0.utf8) }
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
struct KCssScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("CSS scanning test failed")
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
        parser.outline(in: nil).map { "\($0.level):\(parser.storage.string(in: $0.nameRange))" }
    }

    static func explicitTests() {
        let source = "@media (min-width: 600px) {\n  .foo,\n  .日本 {\n    color: #aBcD;\n    margin: -0.5rem;\n    content: \"a\\\"b\";\n  }\n}"
        let p = KSyntaxParserCss(storage: KTextStorage(source))
        checkLabels(p, ["variable:min-width", "keyword:@media", "number:600px",
                        "variable:color", "number:#aBcD", "variable:margin", "number:-0.5rem",
                        "variable:content", "string:\"a\\\"b\""], "CSS basic coloring")
        check(outlineNames(p) == ["0:@media (min-width: 600px)", "1:.foo", "1:.日本"], "CSS outline")
        let context = p.currentContext(at: p.storage.lineRange(atLineIndex: 4).lowerBound + 5)
        check(context.outer == "@media (min-width: 600px)" && context.inner == ".日本", "CSS context")

        let multiline = KSyntaxParserCss(storage: KTextStorage("a {\n  /* {\n  end */\n  content: 'one\n  two';\n  width: 12px;\n}"))
        checkLabels(multiline, ["comment:/* {", "comment:  end */", "variable:content",
                                "string:'one", "string:  two'", "variable:width", "number:12px"], "CSS multiline comment and string")
        check(outlineNames(multiline) == ["0:a"], "Braces in comment")
        let query = KSyntaxParserCss(storage: KTextStorage("@supports (display: grid) {\n@container (width: 100px) {\n}\n}"))
        checkLabels(query, ["variable:display", "keyword:@supports", "variable:width", "keyword:@container", "number:100px"], "Feature queries")
        let numbers = KSyntaxParserCss(storage: KTextStorage("x {\n  unicode-range: U+0000-00FF, U+0131;\n  width: -.5em;\n  color: #12345678;\n}"))
        checkLabels(numbers, ["variable:unicode-range", "variable:width", "number:-.5em", "variable:color", "number:#12345678"], "Number, dimension, Unicode range")

        // 非ASCIIの代替値による誤ったキーワード・16進色への一致は再現しない。
        let fakeQuery = KSyntaxParserCss(storage: KTextStorage("@medi日 (min-width: 1px) {}"))
        checkLabels(fakeQuery, ["number:1px"], "False @media")
        let fakeHex = KSyntaxParserCss(storage: KTextStorage("#日bc #ab日c"))
        checkLabels(fakeHex, [], "False hex colors")
        let custom = KSyntaxParserCss(storage: KTextStorage("ganpi 日本"))
        custom.keywords = [Array("ganpi".utf8), Array("日本".utf8)]
        checkLabels(custom, ["keyword:ganpi", "keyword:日本"], "Custom UTF-8 keywords")

        let word = KSyntaxParserCss(storage: KTextStorage("@media .日本語-foo"))
        check(word.wordRange(at: 2) == 0..<6 && word.wordRange(at: 9) == 8..<15, "CSS words")
        let crlf = KSyntaxParserCss(storage: KTextStorage("ab\r\ncd"))
        check(crlf.wordRange(at: 2) == 0..<2 && crlf.wordRange(at: 3) == 3..<5, "CRLF word boundary")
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
            }
        }
    }

    static func editTests() {
        let storage = KTextStorage("a {\n  /* open\n  body */\n  width: 1px;\n}\n")
        let old = KSyntaxParserCssLegacy(storage: storage)
        let new = KSyntaxParserCss(storage: storage)
        old.noteEdit(oldRange: 0..<0, newCount: storage.count)
        new.noteEdit(oldRange: 0..<0, newCount: storage.count)
        func verify() {
            let source = storage.string(in: 0..<storage.count)
            compareParsers(old, new, source: source)
            check(spans(new) == spans(KSyntaxParserCss(storage: storage)), "Fresh parser after edit: \(String(reflecting: source))")
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }
        verify()
        let comment = storage.lineRange(atLineIndex: 1).lowerBound + 2
        edit(comment..<(comment + 2), "  ")
        edit(comment..<(comment + 2), "/*")
        let insert = storage.lineRange(atLineIndex: 2).lowerBound
        edit(insert..<insert, "more\n")
        edit(insert..<(insert + 5), "")
        edit(2..<3, "")
        edit(2..<2, "{")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserCssLegacy(storage: storage), KSyntaxParserCss(storage: storage), source: source)
            count += 1
        }

        // 代替値の誤一致・CRLF・UTF-8カスタムキーワードは別試験とする。
        let alphabet = ["a", "1", "-", ".", "@", "{", "}", "/", "*", "\"", "'", "\\", ":", ",", " ", "\n", "日"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "a {\n  ", "@media (width: ", "@supports (display: ", "/* open\n", "a {\n content: 'open\n"]
        let values = ["@media", "@container", "and", "important", "日本語", "a\u{301}", "12px", "-.5em", "-20%",
                      "#abc", "#1234", "#ABCDEF", "#12345678", "#123456789", "U+0000-00FF",
                      "display: grid", "color: #fff", "url(http://example.test/a)", "a: b",
                      "\"a\\\"b\"", "'open", "/* x */", "/* {", "x }", ".x,\n.y {"]
        let tails = ["", ";", " }", "\n}", " !important", ";\n  width: 1px;"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in [
            "@media (min-width: 600px) {\n  .foo,\n  .日本 {\n    color: #aBcD;\n    margin: -0.5rem;\n    content: \"a\\\"b\";\n  }\n}",
            "a {\n  /* {\n  end */\n  content: 'one\n  two';\n  width: 12px;\n}",
            "@supports (display: grid) {\n@container (width: 100px) {\n}\n}",
            "x {\n  unicode-range: U+0000-00FF, U+0131;\n  width: -.5em;\n  color: #12345678;\n}",
            "a,\nb\n{\n  margin: 1px;\n}", ".a { content: '{ /* }'; }", "a {\n色: blue;\n}",
            "a {\n  --日本: 1;\n  width: 2px; height: 3px;\n}", "\n\n{\n}",
            "x { /* open\n end */ }", "@media (a:b) and (c:d) {}", "x {\n  a: 1日;\n}"
        ] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-5 CSS parser tests passed. (\(count) differential documents)")
    }
}
