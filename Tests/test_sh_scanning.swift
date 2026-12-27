// Shellパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserShLegacyに変更してコンパイルする。
// 両パーサーの一時コピーでKHeredocEntry/KEndState/KCommandQuoteState/parseLineをinternalにする。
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
    var newlineIndices: [Int] { get }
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

enum KSyntaxType { case sh }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, variable, base }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case method }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["case", "do", "done", "elif", "else", "esac", "fi", "for", "if", "in", "then", "until", "while"].map { Array($0.utf8) }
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
struct KShScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("Shell scanning test failed")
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

    // UI側の行状態とは別に、parseLineの返す状態を直接引き継いだ場合も試験する。
    static func stateSpans(_ parser: KSyntaxParserSh) -> [KAttributedSpan] {
        var state: KSyntaxParserSh.KEndState = .neutral
        var result: [KAttributedSpan] = []
        for line in 0..<parser.storage.hardLineCount {
            let range = parser.storage.lineRange(atLineIndex: line)
            state = parser.parseLine(lineRange: range, clampTo: range, startState: state,
                                     collectSpans: true, spans: &result)
        }
        return result
    }

    static func stateSpans(_ parser: KSyntaxParserShLegacy) -> [KAttributedSpan] {
        var state: KSyntaxParserShLegacy.KEndState = .neutral
        var result: [KAttributedSpan] = []
        for line in 0..<parser.storage.hardLineCount {
            let range = parser.storage.lineRange(atLineIndex: line)
            state = parser.parseLine(lineRange: range, clampTo: range, startState: state,
                                     collectSpans: true, spans: &result)
        }
        return result
    }

    static func checkStateLabels(_ parser: KSyntaxParserSh, _ expected: [String], _ message: String) {
        let actual = stateSpans(parser).map { "\($0.role.rawValue):\(parser.storage.string(in: $0.range))" }
        check(actual == expected, "\(message): \(actual)")
    }

    static func explicitTests() {
        let basic = KSyntaxParserSh(storage: KTextStorage("if [ \"$x\" ]; then\n  echo $NAME ${a:-${b}} $((1 + 2)) $(echo \"$(printf x)\") # note\nfi"))
        checkLabels(basic, ["keyword:if", "string:\"$x\"", "keyword:then", "variable:$NAME", "variable:${a:-${b}}",
                            "variable:$((1 + 2))", "variable:$(echo \"$(printf x)\")", "comment:# note", "keyword:fi"],
                    "Keywords, nested parameter/command/arithmetic expansion")

        let quote = KSyntaxParserSh(storage: KTextStorage("echo $'a\\'b' 'plain' \"a\\\"b\" \"$(echo \"x\")\""))
        checkLabels(quote, ["string:$'a\\'b'", "string:'plain'", "string:\"a\\\"b\"", "string:\"$(echo \"x\")\""],
                    "ANSI-C, single and nested double quotes")

        let pattern = KSyntaxParserSh(storage: KTextStorage("case \"$x\" in\n  'a)'|\"b)\"|c\\)) echo \"$v\" ;; # note\nesac"))
        checkLabels(pattern, ["keyword:case", "string:\"$x\"", "keyword:in",
                              "base:  'a)'|\"b)\"|c\\))", "string:\"$v\"", "comment:# note", "keyword:esac"],
                    "Case pattern skips quoted and escaped closing parentheses")
        let patternLines = KSyntaxParserSh(storage: KTextStorage("case x in\n  # comment\n  'a)'\\)\n  b) echo $a\nesac"))
        checkLabels(patternLines, ["keyword:case", "keyword:in", "base:  # comment", "base:  'a)'\\)",
                                   "base:  b)", "variable:$a", "keyword:esac"], "Case pattern state across lines")

        let functions = KSyntaxParserSh(storage: KTextStorage("function first() {\n}\nsecond ( )\n  { # note\n}\nfunction third {\n}\n# fake() {\n日本語() {\n}\n"))
        check(outlineNames(functions) == ["first", "second", "third", "日本語"], "Function declarations and next-line brace")
        check(functions.outline(in: nil).allSatisfy { $0.kind == .method && $0.level == 0 && !$0.isSingleton }, "Outline item metadata")
        let fake = KSyntaxParserSh(storage: KTextStorage("c日se x in\nfoo() {\n}\n"))
        checkLabels(fake, ["keyword:in"], "No placeholder keyword or fake case state")
        check(outlineNames(fake) == ["foo"], "No fake case hides function")

        let custom = KSyntaxParserSh(storage: KTextStorage("日本 aa日"))
        custom.keywords = [Array("aaa".utf8), Array("日本".utf8)]
        checkLabels(custom, ["keyword:日本"], "Exact UTF-8 keyword")
        let unicode = KSyntaxParserSh(storage: KTextStorage("echo $日本_2 ${日本:-値} $?"))
        checkLabels(unicode, ["variable:$日本_2", "variable:${日本:-値}", "variable:$"], "Unicode variables and legacy special parameter")
        let words = KSyntaxParserSh(storage: KTextStorage("日本_2 123 a\r\nb"))
        check(words.wordRange(at: 2) == 0..<4, "Unicode identifier range")
        check(words.wordRange(at: 6) == nil, "Digit-start word")
        check(words.wordRange(at: 10) == 9..<10 && words.wordRange(at: 11) == 11..<12, "CRLF boundary")

        // 現行UIの行状態伝播の仕様を維持する。parseLineの内部stateは下で別試験。
        let legacyHere = KSyntaxParserSh(storage: KTextStorage("cat <<-\"if\" <<'then'\nif\nthen\nfi"))
        checkLabels(legacyHere, ["keyword:if", "keyword:then", "keyword:fi"], "Legacy UI heredoc line-state behavior")
        checkStateLabels(legacyHere, ["string:if", "string:then", "keyword:fi"], "Heredoc queue through parseLine")
        let here = KSyntaxParserSh(storage: KTextStorage("cat <<-'日'\n本\nif\n\t日\nthen"))
        checkStateLabels(here, ["string:本", "string:if", "string:\t日", "keyword:then"], "Exact Unicode heredoc and tab indentation")
        let noIndent = KSyntaxParserSh(storage: KTextStorage("cat <<EOF\n\tEOF\nif\nEOF\nthen"))
        checkStateLabels(noIndent, ["string:\tEOF", "string:if", "string:EOF", "keyword:then"], "Only <<- permits tabs")
        let composed = KSyntaxParserSh(storage: KTextStorage("cat <<'é'\ne\u{301}\nif\né\nthen"))
        checkStateLabels(composed, ["string:e\u{301}", "string:if", "string:é", "keyword:then"], "Heredoc does not normalize UTF-8")
        let quoteLines = KSyntaxParserSh(storage: KTextStorage("echo \"open\nend\" $NAME\nif"))
        checkStateLabels(quoteLines, ["string:\"open", "string:end\"", "variable:$NAME", "keyword:if"], "Quote state through parseLine")
        let commandLines = KSyntaxParserSh(storage: KTextStorage("x=$(printf \"open\nend\")\nif"))
        checkStateLabels(commandLines, ["variable:$(printf \"open", "string:end\")", "keyword:if"], "Command substitution state through parseLine")
    }

    static func compareParsers(_ old: KSyntaxParserShLegacy, _ new: KSyntaxParserSh, source: String) {
        let a = spans(old)
        let b = spans(new)
        check(a == b, "Coloring mismatch: \(String(reflecting: source)); old: \(a), new: \(b)")
        check(stateSpans(old) == stateSpans(new), "Direct state coloring mismatch: \(String(reflecting: source))")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")
        for index in 0...new.storage.count {
            check(old.wordRange(at: index) == new.wordRange(at: index),
                  "Word range mismatch: \(String(reflecting: source)), \(index)")
            check(old.scanVariableOrSubstitution(lineRange: 0..<old.storage.count, at: index)
                  == new.scanVariableOrSubstitution(lineRange: 0..<new.storage.count, at: index),
                  "Variable range mismatch: \(String(reflecting: source)), \(index)")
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
        // rangeが複数物理行に跨る場合の挙動も比較する。
        if old.storage.count > 0 {
            let full = 0..<old.storage.count
            check(old.attributes(in: full, tabWidth: 4) == new.attributes(in: full, tabWidth: 4),
                  "Multi-line paint mismatch: \(String(reflecting: source))")
        }
    }

    static func editTests() {
        let storage = KTextStorage("case x in\n  'a)'\\)\n  b) echo ${a:-${b}}\nesac\nfoo() {\n  echo $(echo x)\n}")
        let old = KSyntaxParserShLegacy(storage: storage)
        let new = KSyntaxParserSh(storage: storage)
        func verify() {
            compareParsers(old, new, source: storage.string(in: 0..<storage.count))
            let fresh = KSyntaxParserSh(storage: storage)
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
        edit(insert..<insert, "  # extra\n")
        edit(insert..<(insert + 10), "")
        let close = storage.lineRange(atLineIndex: 1).upperBound - 1
        edit(close..<(close + 1), "x")
        edit(close..<(close + 1), ")")
        let caseStart = storage.lineRange(atLineIndex: 0).lowerBound
        edit(caseStart..<(caseStart + 4), "echo")
        edit(caseStart..<(caseStart + 4), "case")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserShLegacy(storage: storage), KSyntaxParserSh(storage: storage), source: source)
            count += 1
        }

        // 非ASCII誤認・CRLF・非ASCIIのheredoc終端は個別試験で確認する。
        let alphabet = ["a", "1", " ", "'", "\"", "\\", "$", "(", ")", "{", "}", "#", "<", ">", ";", "\n"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "case x in\n", "if ", "echo ", "echo \"open\n", "echo 'open\n",
                        "x=$(\n", "x=$(printf \"open\n", "cat <<EOF\n", "cat <<-EOF\n", "function f()\n", "${a:-"]
        let values = ["A", "if then", "case x in", "foo() {", "function f() {", "a) echo $x", "'a)'|\"b)\"",
                      "a\\))", "$NAME", "$?", "${x:-${y}}", "${a:-$(echo \"b\")}", "$(echo x)", "$(echo \"$(echo x)\")",
                      "$((1 + 2))", "$(( ((2)) + 1 ))", "$'a\\'b'", "'a\\'b'", "\"a\\\"b\"", "\"$(echo \"x\")\"",
                      "# comment", "<<EOF", "<<-'EOF'", "EOF", "\tEOF", ")", "}", ";;", "in", "esac"]
        let tails = ["", "\n", " # end", "\n)\nfi", "\nEOF\nthen", "\n}\nfoo() {"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in ["", "\n", "case \"$x\" in\n  'a)'|\"b)\"|c\\)) echo \"$v\" ;; # note\nesac",
                       "case x in\n  # comment\n  'a)'\\)\n  b) echo $a\nesac",
                       "function first() {\n}\nsecond ( )\n  { # note\n}\nfunction third {\n}",
                       "cat <<-\"if\" <<'then'\nif\nthen\nfi", "cat <<EOF\n\tEOF\nif\nEOF\nthen",
                       "echo \"open\nend\" $NAME\nif", "x=$(printf \"open\nend\")\nif",
                       "echo $日本_2 ${日本:-値} $?", "if [ \"$x\" ]; then\n  echo $NAME\nfi",
                       "cat <<EOF\n日本語\nEOF", "echo \"日\""] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-11 Shell parser tests passed. (\(count) differential documents)")
    }
}
