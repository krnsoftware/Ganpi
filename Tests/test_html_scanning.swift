// HTMLパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserHtmlLegacyに変更してコンパイルする。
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

enum KSyntaxType { case html }
enum KFunctionalColor: String, Equatable { case keyword, tag, string, number, comment }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case heading }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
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
struct KHtmlScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("HTML scanning test failed")
        }
    }

    static func spans(_ parser: KSyntaxParser) -> [KAttributedSpan] {
        var result: [KAttributedSpan] = []
        for line in 0..<parser.storage.hardLineCount {
            let range = parser.storage.lineRange(atLineIndex: line)
            // HTMLパーサーは描画時のattributes呼び出し前に行状態を更新する。
            parser.ensureUpToDate(for: range)
            result += parser.attributes(in: range, tabWidth: 4)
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
        let p = KSyntaxParserHtml(storage: KTextStorage(#"<p class="日本" data-x=5>text &amp; &#x1A; </p>"#))
        checkLabels(p, ["tag:<", "keyword:p", "tag:class", "tag:=", "string:\"日本\"",
                        "tag:data-x", "tag:=", "string:5", "tag:>", "number:&amp;",
                        "number:&#x1A;", "tag:</", "keyword:p", "tag:>"], "HTML tag, attributes and entities")
        let declaration = KSyntaxParserHtml(storage: KTextStorage(#"<!DOCTYPE html PUBLIC "a" "b">"#))
        checkLabels(declaration, ["tag:<!", "keyword:DOCTYPE", "tag:html", "tag:PUBLIC",
                                  "string:\"a\"", "string:\"b\"", "tag:>"], "DOCTYPE")

        let comment = KSyntaxParserHtml(storage: KTextStorage("<!-- open\n<h1>skip</h1>\n-->\n<h1>real</h1>"))
        checkLabels(comment, ["comment:<!-- open", "comment:<h1>skip</h1>", "comment:-->",
                              "tag:<", "keyword:h1", "tag:>", "tag:</", "keyword:h1", "tag:>"], "Multiline comment")
        check(outlineNames(comment) == ["1:real"], "Comment heading exclusion")
        let embedded = KSyntaxParserHtml(storage: KTextStorage("<SCRIPT>\n<h1>fake</h1>\n</script no>\n</ScRiPt  >\n<STYLE>\nx { color: red }\n</style>\n<h1>real</h1>"))
        checkLabels(embedded, ["tag:<", "keyword:SCRIPT", "tag:>", "tag:</", "keyword:ScRiPt", "tag:>",
                               "tag:<", "keyword:STYLE", "tag:>", "tag:</", "keyword:style", "tag:>",
                               "tag:<", "keyword:h1", "tag:>", "tag:</", "keyword:h1", "tag:>"], "Script/style state and case-insensitive close")
        check(outlineNames(embedded) == ["1:real"], "Embedded heading exclusion")

        let attr = KSyntaxParserHtml(storage: KTextStorage("<div data-x=\"open\n日本\nclose\" id=x>"))
        checkLabels(attr, ["tag:<", "keyword:div", "tag:data-x", "tag:=", "string:\"open",
                           "string:日本", "string:close\"", "tag:id", "tag:=", "string:x", "tag:>"], "Multiline quoted attribute")
        let quote = KSyntaxParserHtml(storage: KTextStorage(#"<a x="a\" y=b>"#))
        checkLabels(quote, ["tag:<", "keyword:a", "tag:x", "tag:=", "string:\"a\\\"",
                            "tag:y", "tag:=", "string:b", "tag:>"], "HTML backslash is literal")

        let headings = KSyntaxParserHtml(storage: KTextStorage("<h1> First </h1>\n<h2><span>Sub</span> tail</h2>\n<h3>\n  日本語\n</h3>"))
        check(outlineNames(headings) == ["1:First", "2:Sub", "3:日本語"], "Heading outline, inline tags and multiline title")
        let context = headings.currentContext(at: headings.storage.lineRange(atLineIndex: 2).lowerBound)
        check(context.outer == "First" && context.inner == "<span>Sub</span> tail", "Heading context retains whole title")

        // HTML/XML名は非ASCIIも維持する。実体参照の代替値誤一致は除外する。
        let names = KSyntaxParserHtml(storage: KTextStorage("<日本 属性=値>"))
        checkLabels(names, ["tag:<", "keyword:日本", "tag:属性", "tag:=", "string:値", "tag:>"], "Unicode names and value")
        let entity = KSyntaxParserHtml(storage: KTextStorage("&日; &na日me; &amp; &#;"))
        checkLabels(entity, ["number:&amp;", "number:&#;"], "Genuine ASCII entity names")
        let crlf = KSyntaxParserHtml(storage: KTextStorage("<ab\r\ncd>"))
        checkLabels(crlf, ["tag:<", "keyword:ab", "tag:cd", "tag:>"], "CRLF name boundary")
    }

    static func compareParsers(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        let a = spans(old)
        let b = spans(new)
        check(a == b, "Coloring mismatch: \(String(reflecting: source)); old: \(a), new: \(b)")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")
        for index in 0...new.storage.count {
            let previous = old.currentContext(at: index)
            let current = new.currentContext(at: index)
            check(previous.outer == current.outer && previous.inner == current.inner,
                  "Context mismatch: \(String(reflecting: source)), \(index)")
        }
        for line in 0..<new.storage.hardLineCount {
            let range = new.storage.lineRange(atLineIndex: line)
            if range.count > 1 {
                let clipped = (range.lowerBound + 1)..<range.upperBound
                old.ensureUpToDate(for: clipped)
                new.ensureUpToDate(for: clipped)
                check(old.attributes(in: clipped, tabWidth: 4) == new.attributes(in: clipped, tabWidth: 4),
                      "Clipped color mismatch: \(String(reflecting: source))")
                check(old.outline(in: clipped) == new.outline(in: clipped), "Clipped outline mismatch")
            }
        }
        if new.storage.count > 0 {
            let all = 0..<new.storage.count
            old.ensureUpToDate(for: all)
            new.ensureUpToDate(for: all)
            check(old.attributes(in: all, tabWidth: 4) == new.attributes(in: all, tabWidth: 4),
                  "Multiline attributes mismatch: \(String(reflecting: source))")
        }
    }

    static func editTests() {
        let storage = KTextStorage("<script>\n<h1>hidden</h1>\n</script>\n<h2>visible</h2>\n")
        let old = KSyntaxParserHtmlLegacy(storage: storage)
        let new = KSyntaxParserHtml(storage: storage)
        old.noteEdit(oldRange: 0..<0, newCount: storage.count)
        new.noteEdit(oldRange: 0..<0, newCount: storage.count)
        func verify() {
            let source = storage.string(in: 0..<storage.count)
            compareParsers(old, new, source: source)
            check(spans(new) == spans(KSyntaxParserHtml(storage: storage)),
                  "Fresh parser after edit: \(String(reflecting: source))")
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }
        verify()
        edit(1..<7, "div")
        edit(1..<4, "script")
        let insert = storage.lineRange(atLineIndex: 1).lowerBound
        edit(insert..<insert, "more\n")
        edit(insert..<(insert + 5), "")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserHtmlLegacy(storage: storage), KSyntaxParserHtml(storage: storage), source: source)
            count += 1
        }

        // 非ASCII実体参照・CRLFの代替値誤一致は別試験で確認する。
        let alphabet = ["<", ">", "/", "!", "?", "-", "=", "\"", "'", " ", "\n", "&", ";", "a", "1"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "<div ", "<!-- open\n", "<script>\n", "<style>\n", "<h1>", "<div x=\"open\n"]
        let values = ["<h1>title</h1>", "<H2>日本</H2>", "<h3><span>abc</span></h3>",
                      "<日本 属性=値>", "<br/>", "</script>", "</ScRiPt   >", "</scriptx>",
                      "</script not really>", "</STYLE>", "class=\"a\"", "data-x=5", "id='open",
                      "&amp;", "&#123;", "&#x1A;", "&;", "&#;", "&bad", "a\u{301}", "日本語",
                      "<!-- comment -->", "-->", "<h1", ">", "</h1", "\"a\\\" b\""]
        let tails = ["", ">", "\n", "\n<h2>next</h2>", " </h1>", " x=1>"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in [
            #"<p class="日本" data-x=5>text &amp; &#x1A; </p>"#,
            #"<a x="a\" y=b>"#, "<!DOCTYPE html PUBLIC \"a\" \"b\">", "<?xml version='1.0'?>",
            "<!-- open\n<h1>skip</h1>\n-->\n<h1>real</h1>",
            "<SCRIPT>\n<h1>fake</h1>\n</script no>\n</ScRiPt  >\n<STYLE>\nx { color: red }\n</style>\n<h1>real</h1>",
            "<div data-x=\"open\n日本\nclose\" id=x>",
            "<h1> First </h1>\n<h2><span>Sub</span> tail</h2>\n<h3>\n  日本語\n</h3>",
            "<h1></h1><h2>  </h2>", "<h1>\n<span>\n日本\n</span>\n</h1>",
            "<h1 title='x>y'>text</h1>", "a<!--<h1>x</h1>-->b", "<h1anything>text</h10>",
            "<script>\n</script日>\n</script>\n<h2>done</h2>", "<a x=\n  5>",
            "<div 👨‍👩‍👧‍👦=1>", "\n\n<h6>x</h6>\n"
        ] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-6 HTML parser tests passed. (\(count) differential documents)")
    }
}
