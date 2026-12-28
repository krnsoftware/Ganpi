// 現行のShellパーサーとlibkindstringの実走査APIを使用する着色試験。
// UI・配色設定・補完部分だけをスタブにする。
import Foundation

enum KDirection: Int {
    case forward = 1, backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var hardLineCount: Int { get }
    var newlineIndices: [Int] { get }
    func lineIndex(at characterIndex: Int) -> Int
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int>
    func ascii(at index: Int) -> UInt8?
    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>?
    func compare(_ range: Range<Int>, with string: String) -> Int?
    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)?
    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool, direction: KDirection) -> Range<Int>?
    func string(in range: Range<Int>) -> String
    func stringIfValid(in range: Range<Int>) -> String?
}

final class KTextStorage: KTextStorageReadable {
    private let _indexed: KIndexedString
    private var _newlines: [Int] = []

    init(_ source: String) {
        _indexed = try! KIndexedString(source)
        rebuildLineIndex()
    }

    var count: Int { _indexed.count }
    var hardLineCount: Int { _newlines.count + 1 }
    var newlineIndices: [Int] { _newlines }

    private func rebuildLineIndex() {
        _newlines = (0..<count).filter { ascii(at: $0) == FC.lf }
    }

    func replace(in range: Range<Int>, with string: String) -> KIndexedString.EditResult {
        let edit = try! _indexed.replace(in: range, with: string)
        rebuildLineIndex()
        return edit
    }

    func lineIndex(at characterIndex: Int) -> Int {
        _newlines.filter { $0 < characterIndex }.count
    }

    func lineRange(atLineIndex lineIndex: Int) -> Range<Int> {
        let start = lineIndex == 0 ? 0 : _newlines[lineIndex - 1] + 1
        let end = lineIndex < _newlines.count ? _newlines[lineIndex] : count
        return start..<end
    }

    func ascii(at index: Int) -> UInt8? {
        try? _indexed.ascii(at: index)
    }

    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>? {
        try? _indexed.find(needle, in: range, direction: direction == .forward ? .forward : .backward)
    }

    func compare(_ range: Range<Int>, with string: String) -> Int? {
        try? _indexed.compare(range, with: string)
    }

    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)? {
        guard let result = try? _indexed.scan(in: range, targets: targets, escape: escape) else { return nil }
        return (result.index, result.ascii)
    }

    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool, direction: KDirection) -> Range<Int>? {
        try? _indexed.skip(in: range, allowed: allowed, includeNonASCII: includeNonASCII,
                           direction: direction == .forward ? .forward : .backward)
    }

    func string(in range: Range<Int>) -> String {
        try! _indexed.string(in: range)
    }

    func stringIfValid(in range: Range<Int>) -> String? {
        try? _indexed.string(in: range)
    }
}

enum KSyntaxType { case sh }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, variable, base }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem {
    enum Kind { case `class`, module, method, heading }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

class KSyntaxParser {
    let storage: KTextStorageReadable
    private static let _shKeywords: [[UInt8]] = {
        let source = try! String(contentsOfFile: "Ganpi/Resources/Keywords/keyword_sh.txt", encoding: .utf8)
        return source.split(whereSeparator: { $0.isNewline })
            .map { Array($0.utf8) }
            .sorted { $0.lexicographicallyPrecedes($1) }
    }()
    var keywords: [[UInt8]] { Self._shKeywords }

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
    func noteEdit(oldRange: Range<Int>, newCount: Int) {}
    func ensureUpToDate(for range: Range<Int>) {}
    func consumeRescanPlan(for range: Range<Int>) -> (startLine: Int, minLine: Int, spliceIndex: Int, lineDelta: Int) {
        (0, 0, 0, 0)
    }
    func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] { [] }
    func wordRange(at index: Int) -> Range<Int>? { nil }
    func outline(in range: Range<Int>?) -> [KOutlineItem] { [] }
    func currentContext(at index: Int) -> (outer: String?, inner: String?) { (nil, nil) }
    func makeSpan(range: Range<Int>, role: KFunctionalColor) -> KAttributedSpan {
        KAttributedSpan(range: range, role: role)
    }
}

@main
struct KIndexedShParserTests {
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        checks += 1
        precondition(condition(), "\(message) (line \(line))")
    }

    static func spans(_ parser: KSyntaxParser) -> [KAttributedSpan] {
        let storage = parser.storage
        var result: [KAttributedSpan] = []
        for line in 0..<storage.hardLineCount {
            result += parser.attributes(in: storage.lineRange(atLineIndex: line), tabWidth: 4)
        }
        return result
    }

    static func labels(_ spans: [KAttributedSpan], in storage: KTextStorageReadable) -> [String] {
        spans.map { "\($0.role.rawValue):\(storage.string(in: $0.range))" }
    }

    static func checkLabels(_ lines: [String], _ expected: [String], line: Int = #line) {
        let storage = KTextStorage(lines.joined(separator: "\n"))
        let parser = KSyntaxParserSh(storage: storage)
        let actual = labels(spans(parser), in: storage)
        check(actual == expected, "\(actual) != \(expected)", line: line)
        if storage.count > 0 {
            check(labels(parser.attributes(in: 0..<storage.count, tabWidth: 4), in: storage) == expected,
                  "Multi-line range", line: line)
        }
    }

    static func locate(_ text: String, in storage: KTextStorageReadable) -> Range<Int> {
        guard let range = storage.find(text, in: 0..<storage.count, direction: .forward) else {
            fatalError("Missing test text: " + text)
        }
        return range
    }

    static func outlineNames(_ parser: KSyntaxParser) -> [String] {
        parser.outline(in: nil).map { parser.storage.string(in: $0.nameRange) }
    }

    static func ordinaryTests() {
        checkLabels(["if [ \"$x\" ]; then",
                     "  echo $NAME ${a:-${b}} $((1 + 2)) $(echo \"$(printf x)\") # note", "fi"],
                    ["keyword:if", "string:\"$x\"", "keyword:then", "variable:$NAME",
                     "variable:${a:-${b}}", "variable:$((1 + 2))", "variable:$(echo \"$(printf x)\")",
                     "comment:# note", "keyword:fi"])
        checkLabels(["echo $'a\\'b' 'plain' \"a\\\"b\" \"$(echo \"x\")\""],
                    ["string:$'a\\'b'", "string:'plain'", "string:\"a\\\"b\"", "string:\"$(echo \"x\")\""])
        checkLabels(["echo $日本_2 ${日本:-値} $?"],
                    ["variable:$日本_2", "variable:${日本:-値}", "variable:$"])
        checkLabels(["c日se x in", "foo() {"], ["keyword:in"])
        checkLabels(["case \"$x\" in", "  'a)'|\"b)\"|c\\)) echo \"$v\" ;; # note", "esac"],
                    ["keyword:case", "string:\"$x\"", "keyword:in", "base:  'a)'|\"b)\"|c\\))",
                     "string:\"$v\"", "comment:# note", "keyword:esac"])
        checkLabels(["case x in", "  # comment", "  'a)'\\)", "  b) echo $a", "esac"],
                    ["keyword:case", "keyword:in", "base:  # comment", "base:  'a)'\\)",
                     "base:  b)", "variable:$a", "keyword:esac"])
        checkLabels(["case x in a) echo $x ;;", "if"],
                    ["keyword:case", "keyword:in", "variable:$x", "keyword:if"])
        checkLabels(["echo \"case x in\" # case x in", "then"],
                    ["string:\"case x in\"", "comment:# case x in", "keyword:then"])
        checkLabels(["(( n << 2 ))", "echo $((1 << 2))", "if"],
                    ["variable:$((1 << 2))", "keyword:if"])
        checkLabels(["cat <<< \"x\"", "then"], ["string:\"x\"", "keyword:then"])

        let parser = KSyntaxParserSh(storage: KTextStorage(
            "function first() {\n}\nsecond ( )\n  { # note\n}\nfunction third {\n}\n# fake() {\n日本語() {\n}"))
        check(outlineNames(parser) == ["first", "second", "third", "日本語"], "Function declarations")
        let words = KSyntaxParserSh(storage: KTextStorage("日本_2 123 a\r\nb"))
        check(words.wordRange(at: 2) == 0..<4, "Unicode identifier")
        check(words.wordRange(at: 6) == nil, "Digit-start word")
        check(words.wordRange(at: 10) == 9..<10 && words.wordRange(at: 11) == 11..<12, "CRLF boundary")
    }

    static func quoteTests() {
        checkLabels(["echo \"open", "", "# not a comment $NAME", "end\" $NAME # tail", "if"],
                    ["string:\"open", "string:# not a comment $NAME", "string:end\"",
                     "variable:$NAME", "comment:# tail", "keyword:if"])
        checkLabels(["echo 'open", "", "# second\\' $NAME", "then"],
                    ["string:'open", "string:# second\\'", "variable:$NAME", "keyword:then"])
        checkLabels(["echo 'a\\'", "if"], ["string:'a\\'", "keyword:if"])
        checkLabels(["echo $'open", "# a\\'b", "end' # tail", "then"],
                    ["string:$'open", "string:# a\\'b", "string:end'", "comment:# tail", "keyword:then"])
        checkLabels(["echo \\\" \\# \\$NAME", "if"], ["keyword:if"])
        checkLabels(["x=$(printf \"open", "end\") $NAME # tail", "if"],
                    ["variable:$(printf \"open", "string:end\")", "variable:$NAME",
                     "comment:# tail", "keyword:if"])
        checkLabels(["x=$(", "", "echo $NAME", ") \"$v\" # tail", "then"],
                    ["variable:$(", "variable:echo $NAME", "variable:)", "string:\"$v\"",
                     "comment:# tail", "keyword:then"])
        checkLabels(["x=$(", "echo x", ") \"open", "# inside", "end\"", "if"],
                    ["variable:$(", "variable:echo x", "variable:)", "string:\"open",
                     "string:# inside", "string:end\"", "keyword:if"])

        let storage = KTextStorage("echo \"first\n# inside\nlast\" # tail")
        let parser = KSyntaxParserSh(storage: storage)
        let line = storage.lineRange(atLineIndex: 1)
        let range = (line.lowerBound + 2)..<line.upperBound
        check(parser.attributes(in: range, tabWidth: 4) == [KAttributedSpan(range: range, role: .string)],
              "Wrapped portion of continued quote")
    }

    static func heredocTests() {
        checkLabels(["cat <<EOF", "if $NAME # body", "", "EOF", "then"],
                    ["string:if $NAME # body", "string:EOF", "keyword:then"])
        checkLabels(["cat <<-\"if\" <<'then'", "if", "then", "fi"],
                    ["string:if", "string:then", "keyword:fi"])
        checkLabels(["cat <<-'日'", "本", "if", "\t日", "then"],
                    ["string:本", "string:if", "string:\t日", "keyword:then"])
        checkLabels(["cat <<EOF", "\tEOF", "if", "EOF ", "EOF", "then"],
                    ["string:\tEOF", "string:if", "string:EOF ", "string:EOF", "keyword:then"])
        checkLabels(["cat <<'é'", "e\u{301}", "if", "é", "then"],
                    ["string:e\u{301}", "string:if", "string:é", "keyword:then"])
        checkLabels(["cat <<E\"OF\"", "if", "EOF", "then"],
                    ["string:if", "string:EOF", "keyword:then"])
        checkLabels(["cat <<\\END", "if", "END", "then"],
                    ["string:if", "string:END", "keyword:then"])
        checkLabels(["cat <<''", "if", "", "then"], ["string:if", "keyword:then"])
        checkLabels(["cat <<\"END MARK\"", "if", "END MARK", "then"],
                    ["string:if", "string:END MARK", "keyword:then"])

        let storage = KTextStorage([
            "echo \"open", "quote_fake() {", "end\"",
            "cat <<EOF", "heredoc_fake() {", "EOF",
            "x=$(", "function substitution_fake {", ")",
            "real() {", "}"
        ].joined(separator: "\n"))
        let parser = KSyntaxParserSh(storage: storage)
        // 画面の着色を要求する前でもアウトラインの状態は正しくなければならない。
        check(outlineNames(parser) == ["real"], "Ignore functions inside strings/heredocs/substitutions")
    }

    static func editingTests() {
        let source = (["echo \"open"] +
                      Array(repeating: "# continued", count: 420) +
                      ["end\" $NAME", "if"]).joined(separator: "\n")
        let storage = KTextStorage(source)
        let parser = KSyntaxParserSh(storage: storage)
        let continued = storage.lineRange(atLineIndex: 410)
        check(parser.attributes(in: continued, tabWidth: 4) == [KAttributedSpan(range: continued, role: .string)],
              "Initial request more than 200 lines after quote start")

        let opening = locate("\"", in: storage)
        let remove = storage.replace(in: opening, with: "")
        parser.noteEdit(oldRange: remove.oldRange, newCount: remove.newRange.count)
        let comment = storage.lineRange(atLineIndex: 410)
        check(parser.attributes(in: comment, tabWidth: 4) == [KAttributedSpan(range: comment, role: .comment)],
              "Edit before currently cached region")
        let restore = storage.replace(in: opening.lowerBound..<opening.lowerBound, with: "\"")
        parser.noteEdit(oldRange: restore.oldRange, newCount: restore.newRange.count)
        check(parser.attributes(in: continued, tabWidth: 4) == [KAttributedSpan(range: continued, role: .string)],
              "Restore open quote")
        check(spans(parser) == spans(KSyntaxParserSh(storage: storage)), "Quote state after editing")

        let here = KTextStorage("cat <<EOF\n# body\nEOF\nreal() {\n  if\n}")
        let hereParser = KSyntaxParserSh(storage: here)
        check(outlineNames(hereParser) == ["real"], "Initial heredoc outline")
        let terminator = here.lineRange(atLineIndex: 2)
        let edit = here.replace(in: terminator, with: "END")
        hereParser.noteEdit(oldRange: edit.oldRange, newCount: edit.newRange.count)
        let insert = here.lineRange(atLineIndex: 1).lowerBound
        let newline = here.replace(in: insert..<insert, with: "new line\n")
        hereParser.noteEdit(oldRange: newline.oldRange, newCount: newline.newRange.count)
        check(outlineNames(hereParser).isEmpty, "Unterminated heredoc hides functions after two edits")
        let close = here.replace(in: locate("END", in: here), with: "EOF")
        hereParser.noteEdit(oldRange: close.oldRange, newCount: close.newRange.count)
        check(outlineNames(hereParser) == ["real"], "Restored heredoc terminator")
        let deletion = here.replace(in: locate("new line\n", in: here), with: "")
        hereParser.noteEdit(oldRange: deletion.oldRange, newCount: deletion.newRange.count)
        check(spans(hereParser) == spans(KSyntaxParserSh(storage: here)), "Heredoc state after newline removal")

        // 編集後、末尾の行から着色を要求しても、新規パーサーと一致すること。
        let fragments = ["", "a", "if", "case x in", "(", ")", "cat <<EOF", "EOF", "\"", "'", "\\",
                         "\n", "#", "$(", "$NAME", "\t", "日", "a\u{301}", "\r"]
        var random: UInt64 = 0x90525ab3
        func next(_ bound: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Int((random >> 32) % UInt64(bound))
        }
        for _ in 0..<400 {
            let start = next(here.count + 1)
            let end = start + next(min(7, here.count - start) + 1)
            let replacement = fragments[next(fragments.count)]
            let edit = here.replace(in: start..<end, with: replacement)
            hereParser.noteEdit(oldRange: edit.oldRange, newCount: edit.newRange.count)
            let last = here.lineRange(atLineIndex: here.hardLineCount - 1)
            _ = hereParser.attributes(in: last, tabWidth: 4)
            let fresh = KSyntaxParserSh(storage: here)
            let expected = spans(fresh)
            check(spans(hereParser) == expected, "Cached coloring after edit")
            check(hereParser.attributes(in: 0..<here.count, tabWidth: 4) == expected, "Multi-line coloring after edit")
            check(outlineNames(hereParser) == outlineNames(fresh), "Cached outline after edit")
        }
    }

    static func main() {
        ordinaryTests()
        quoteTests()
        heredocTests()
        editingTests()
        print("All indexed Shell parser tests passed. (\(checks) checks)")
    }
}
