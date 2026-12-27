// JSONパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserJsonLegacyに変更してコンパイルする。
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

enum KSyntaxType { case json }
enum KFunctionalColor: String, Equatable { case keyword, variable, string, number }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case module }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["false", "null", "true"].map { Array($0.utf8) }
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
struct KJsonScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            // 最適化ビルドでも失敗箇所を出す。
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("JSON scanning test failed")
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
        let source = #"{"日本語": "a\"b", "n": -1.2e+3, "ok": true, "none": null, "f": false}"#
        let p = KSyntaxParserJson(storage: KTextStorage(source))
        checkLabels(p, [#"variable:"日本語""#, #"string:"a\"b""#, #"variable:"n""#,
                        "number:-1.2e+3", #"variable:"ok""#, "keyword:true",
                        #"variable:"none""#, "keyword:null", #"variable:"f""#, "keyword:false"], "JSON basic coloring")
        check(outlineNames(p) == ["0:日本語", "0:n", "0:ok", "0:none", "0:f"], "JSON outline")
        check(p.wordRange(at: 2) == 2..<5, "Unicode key word")
        let context = p.currentContext(at: 3)
        check(context.outer == "日本語" && context.inner == nil, "Unicode key context")

        let nested = KSyntaxParserJson(storage: KTextStorage(#"{"root":{"x":1,"arr":[{"y":false}]}}"#))
        check(outlineNames(nested) == ["0:root", "1:x", "1:arr", "2:y"], "Nested outline")

        let multiline = KSyntaxParserJson(storage: KTextStorage("{\"k\":\"open\nbody\nclose\", \"n\":7}"))
        checkLabels(multiline, ["variable:\"k\"", "string:\"open", "string:body",
                                "string:close\"", "variable:\"n\"", "number:7"], "Multiline string state")
        let escaped = KSyntaxParserJson(storage: KTextStorage("\"open\\\ntrue\nclose\""))
        checkLabels(escaped, ["string:\"open\\", "string:true", "string:close\""], "Line state and trailing escape")
        let crossLineKey = KSyntaxParserJson(storage: KTextStorage("{\"key\"\n  : 1}"))
        checkLabels(crossLineKey, ["variable:\"key\"", "number:1"], "Key colon on next line")
        check(outlineNames(crossLineKey) == ["0:key"], "Multiline key outline")

        // 非ASCIIは識別子に含めるが、代替値のASCIIキーワードとは一致させない。
        let fake = KSyntaxParserJson(storage: KTextStorage("f日lse 日true null日"))
        checkLabels(fake, [], "False keyword")
        let custom = KSyntaxParserJson(storage: KTextStorage("ganpi 日本語"))
        custom.keywords = [Array("ganpi".utf8), Array("日本語".utf8)]
        checkLabels(custom, ["keyword:ganpi", "keyword:日本語"], "Custom UTF-8 keywords")
        let unicodeWord = KSyntaxParserJson(storage: KTextStorage("abc日本_1 |"))
        check(unicodeWord.wordRange(at: 3) == 0..<7, "Unicode identifier word")
        let crlf = KSyntaxParserJson(storage: KTextStorage("abc\r\nxyz"))
        check(crlf.wordRange(at: 3) == 0..<3 && crlf.wordRange(at: 4) == 4..<7, "CRLF word boundary")
    }

    static func compareParsers(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        let previousSpans = spans(old)
        let currentSpans = spans(new)
        check(previousSpans == currentSpans, "Coloring mismatch: \(String(reflecting: source)); old: \(previousSpans), new: \(currentSpans)")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")
        for index in 0...new.storage.count {
            check(old.wordRange(at: index) == new.wordRange(at: index), "Word range mismatch: \(String(reflecting: source)), \(index)")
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
        let storage = KTextStorage("{\"k\":\"open\nbody\nclose\", \"n\":7}\n")
        let old = KSyntaxParserJsonLegacy(storage: storage)
        let new = KSyntaxParserJson(storage: storage)
        old.noteEdit(oldRange: 0..<0, newCount: storage.count)
        new.noteEdit(oldRange: 0..<0, newCount: storage.count)
        func verify() {
            let source = storage.string(in: 0..<storage.count)
            compareParsers(old, new, source: source)
            check(spans(new) == spans(KSyntaxParserJson(storage: storage)), "Fresh parser after edit: \(String(reflecting: source))")
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }

        verify()
        let end = storage.lineRange(atLineIndex: 0).upperBound
        edit(end..<end, "\"")
        edit(end..<(end + 1), "")
        let insert = storage.lineRange(atLineIndex: 1).lowerBound
        edit(insert..<insert, "more\n")
        edit(insert..<(insert + 5), "")
        edit(0..<1, "[{")
        edit(0..<2, "{")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserJsonLegacy(storage: storage), KSyntaxParserJson(storage: storage), source: source)
            count += 1
        }

        // Skeletonの代替値との誤一致、CRLF、およびUTF-8カスタムキーワードは別試験とする。
        let alphabet = ["a", "1", "-", ".", "\"", "\\", "{", "}", ":", ",", " ", "\n", "日", "true"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "{\"k\":", "[", "{\"outer\": {", "{\"日本語\"\n: ", "\"open\n"]
        let values = ["true", "false", "null", "false1", "日true", "null日本", "12.3e-4", "-0", "-.5",
                      "1e++2", "-", "{}", "[]", "[1,2]", "{\"x\":false}", "\"a\\\"b\"",
                      "\"open", "\"日本語\"", "\"👨‍👩‍👧‍👦\"", "\"a\\\\b\"", "\"\\", "a\u{301}", "\"\\\""]
        let tails = ["", "}", "\n", "\n\"next\": null", ",\"s\":2}", " \t\n\"x\""]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in [
            #"{"日本語": "a\"b", "n": -1.2e+3, "ok": true, "none": null, "f": false}"#,
            #"{"root":{"x":1,"arr":[{"y":false}]}}"#,
            "{\"k\":\"open\nbody\nclose\", \"n\":7}",
            "{\"key\"\n  : 1}", "{\"\": 0, \"x\": \"\"}",
            "[{\"a\":1},{\"b\":2}]", "{[}]", "\n\ntrue\n",
            "{\"key\"" + String(repeating: " ", count: 64) + ": 0}",
            "{\"key\"" + String(repeating: " ", count: 63) + ": 0}",
            "\"open\\\ntrue\nclose\"", "12..34 +5 -1e-3 2E+4"
        ] {
            verify(source)
        }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-4 JSON parser tests passed. (\(count) differential documents)")
    }
}
