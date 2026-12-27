// Rubyパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserRubyLegacyに変更してコンパイルする。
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

enum KSyntaxType { case ruby }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number, variable }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case module, `class`, method }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["BEGIN", "END", "__ENCODING__", "__FILE__", "__LINE__", "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif", "end", "ensure", "extend", "false", "for", "if", "in", "include", "load", "module", "next", "nil", "not", "or", "prepend", "private", "protected", "public", "redo", "require", "require_relative", "rescue", "retry", "return", "self", "super", "then", "true", "undef", "unless", "until", "when", "while", "yield"].map { Array($0.utf8) }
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
struct KRubyScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("Ruby scanning test failed")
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
        let structure = KSyntaxParserRuby(storage: KTextStorage("module Foo\n  class A::B\n    def self.run?(x)\n      @v = :ok\n      @@count = 1_000.5\n      $global = $1\n      return true # note\n    end\n  end\nend\n__END__\ndef Hidden"))
        checkLabels(structure, ["keyword:module", "keyword:class", "keyword:def", "keyword:self",
                               "variable:@v", "variable::ok", "variable:@@count", "number:1_000.5",
                               "variable:$global", "variable:$1", "keyword:return", "keyword:true", "comment:# note",
                               "keyword:end", "keyword:end", "keyword:end", "comment:__END__", "comment:def Hidden"],
                    "Variables, symbols, methods, directives")
        let outline = structure.outline(in: nil)
        check(outlineNames(structure) == ["Foo", "A::B", "run?"], "Module, class and singleton outline")
        check(outline.map { $0.kind } == [.module, .class, .method] && outline.map { $0.level } == [0, 0, 1],
              "Outline kinds and levels")
        check(outline.map { $0.isSingleton } == [false, false, true], "Singleton method outline")
        let context = structure.currentContext(at: structure.storage.lineRange(atLineIndex: 6).lowerBound + 8)
        check(context.outer == "A::B" && context.inner == ".run?", "Class and singleton method context")
        let afterEnd = structure.currentContext(at: structure.storage.count)
        check(afterEnd.outer == nil && afterEnd.inner == nil, "No context after __END__")
        let methods = KSyntaxParserRuby(storage: KTextStorage("def []=(x)\nend\ndef value!\nend\ndef Klass.go\nend"))
        check(outlineNames(methods) == ["[]=", "value!", "go"], "Operators and suffixes")

        let regex = KSyntaxParserRuby(storage: KTextStorage("a = /[a/b]\\/c/im # note\nx = 12 / 3\nreturn /a/日"))
        checkLabels(regex, ["string:/[a/b]\\/c/im", "comment:# note", "number:12", "number:3",
                            "keyword:return", "string:/a/"], "Regex classes, escaped slash, flags and division")
        let regexLines = KSyntaxParserRuby(storage: KTextStorage("x = /[a\nb]/im # note\nreturn nil"))
        checkLabels(regexLines, ["string:/[a", "string:b]/", "comment:# note", "keyword:return", "keyword:nil"],
                    "Regex character class across lines")

        let percent = KSyntaxParserRuby(storage: KTextStorage("x = %q{outer{inner}end} # comment\nr = %r(a(b)c)i\nwords = %w[a b]"))
        checkLabels(percent, ["string:%q{outer{inner}end}", "comment:# comment", "string:%r(a(b)c)", "string:%w[a b]"],
                    "Nested percent literals")
        let percentLines = KSyntaxParserRuby(storage: KTextStorage("x = %q{open{\ninner}\nend} # after\nreturn true"))
        checkLabels(percentLines, ["string:%q{open{", "string:inner}", "string:end}", "comment:# after",
                                   "keyword:return", "keyword:true"], "Percent nesting across lines")
        let percentRegex = KSyntaxParserRuby(storage: KTextStorage("x = %r(open(\ninner)\nend)i # after\nreturn nil"))
        checkLabels(percentRegex, ["string:%r(open(", "string:inner)", "string:end)", "comment:# after",
                                   "keyword:return", "keyword:nil"], "Percent regex nesting across lines")
        let unicodePercent = KSyntaxParserRuby(storage: KTextStorage("v = %q★a日☆\n★ # after\nreturn true"))
        checkLabels(unicodePercent, ["string:%q★a日☆", "string:★", "comment:# after", "keyword:return", "keyword:true"],
                    "Exact Unicode percent delimiter")

        let quote = KSyntaxParserRuby(storage: KTextStorage("x = \"open\nend\" # note\n'one'\nreturn true"))
        checkLabels(quote, ["string:\"open", "string:end\"", "comment:# note", "string:'one'", "string:'one'",
                            "keyword:return", "keyword:true"], "Legacy quote span order and line-end duplicate")
        let heredoc = KSyntaxParserRuby(storage: KTextStorage("x = <<~DOC\nbody\n  DOC\nreturn nil"))
        checkLabels(heredoc, ["string:<<~DOC", "string:body", "string:  DOC", "keyword:return", "keyword:nil"],
                    "Indented heredoc")
        let exactHere = KSyntaxParserRuby(storage: KTextStorage("x = <<'日'\n本\na\n日\nreturn nil"))
        checkLabels(exactHere, ["string:'日'", "string:'日'", "string:<<'日'", "string:本", "string:a", "string:日",
                                "keyword:return", "keyword:nil"], "Exact Unicode heredoc label")
        let comments = KSyntaxParserRuby(storage: KTextStorage("=begin\nignored \"quote\n=end\nreturn true\n__END__\nclass X"))
        checkLabels(comments, ["comment:=begin", "comment:ignored \"quote", "comment:=end", "keyword:return",
                               "keyword:true", "comment:__END__", "comment:class X"], "Comment directives")

        let fake = KSyntaxParserRuby(storage: KTextStorage("cl日ss Fake\nr日ise /x/\nclass Real\nreturn /x/日"))
        checkLabels(fake, ["keyword:class", "keyword:return", "string:/x/"], "No placeholder keyword or regex flags")
        check(outlineNames(fake) == ["Real"], "No placeholder declaration")
        let unicode = KSyntaxParserRuby(storage: KTextStorage("class 日本\n  def 実行!\n    @日本 = :実行\n  end\nend"))
        check(outlineNames(unicode) == ["日本", "実行!"], "Unicode outline")
        let unicodeContext = unicode.currentContext(at: unicode.storage.count)
        check(unicodeContext.outer == "日本" && unicodeContext.inner == "#実行!", "Actual Unicode context")
        let custom = KSyntaxParserRuby(storage: KTextStorage("日本 aa日"))
        custom.keywords = [Array("aaa".utf8), Array("日本".utf8)]
        checkLabels(custom, ["keyword:日本"], "Exact UTF-8 custom keyword")

        let words = KSyntaxParserRuby(storage: KTextStorage("日本! 123 a\r\nb"))
        check(words.wordRange(at: 2) == 0..<3, "Unicode word with suffix")
        check(words.wordRange(at: 5) == nil, "Digit-start word")
        check(words.wordRange(at: 9) == 8..<9 && words.wordRange(at: 10) == 10..<11, "CRLF separates words")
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
        let storage = KTextStorage("class A\n  def run\n    x = %q{open{\ninner}\nend}\n    y = <<DOC\nbody\nDOC\n    return 1\n  end\nend")
        let old = KSyntaxParserRubyLegacy(storage: storage)
        let new = KSyntaxParserRuby(storage: storage)
        func verify() {
            compareParsers(old, new, source: storage.string(in: 0..<storage.count))
            let fresh = KSyntaxParserRuby(storage: storage)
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
        let label = storage.lineRange(atLineIndex: 5).upperBound - 3
        edit(label..<(label + 3), "NEW")
        edit(label..<(label + 3), "DOC")
        let delimiter = storage.lineRange(atLineIndex: 2).lowerBound + 10
        edit(delimiter..<(delimiter + 1), "[")
        edit(delimiter..<(delimiter + 1), "{")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserRubyLegacy(storage: storage), KSyntaxParserRuby(storage: storage), source: source)
            count += 1
        }

        // 非ASCIIの区切り文字、誤認、CRLFは個別試験で確認する。
        let alphabet = ["a", "1", "_", " ", "'", "\"", "/", "[", "]", "{", "}", "\\", "#", "%", "<", "\n"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "class A\n  ", "def f(x)\n", "return ", "x = /open[\n", "x = %q{open{\n",
                        "x = %r(open(\n", "x = <<DOC\n", "\"open\n", "'open\n", "=begin\n", "__END__\n"]
        let values = ["A", "return true", "def self.run?", "def []=", "class Foo::Bar", "module M", "if /a/",
                      "x / 2", "/[a/b]/im", "/a\\/b/", "%q{a{b}c}", "%w[a b]", "%r(a(b)c)i",
                      "%q)a(", "%q\\abc\\", "%q", "%r", "<<DOC", "<<~DOC", "<<'DOC'", "DOC",
                      "1_000.5", ":foo?", "@@name", "$123", "'abc'", "\"a\\\"b\"", "# comment", "=end"]
        let tails = ["", "\n", " # end", "\nend\n", "\nDOC\nreturn nil", "\n} ) ] /\nclass Next"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in ["", "\n", "module Foo\n  class A::B\n    def self.run?(x)\n      return true\n    end\n  end\nend",
                       "def []=(x)\nend\ndef value!\nend\ndef Klass.go\nend",
                       "x = /[a\nb]/im # note\nreturn nil", "x = %q{open{\ninner}\nend} # after\nreturn true",
                       "x = %r(open(\ninner)\nend)i # after\nreturn nil",
                       "x = <<~DOC\nbody\n  DOC\nreturn nil", "x = <<'DOC'\nbody\nDOC\nreturn nil",
                       "=begin\nignored \"quote\n=end\nreturn true\n__END__\nclass X",
                       "x = \"open\nend\" # note\n'one'\nreturn true", "x = <<EOF\n日\nEOF", "@日本 = :実行"] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-10 Ruby parser tests passed. (\(count) differential documents)")
    }
}
