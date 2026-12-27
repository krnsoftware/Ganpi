// PHPパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserPhpLegacyに変更してコンパイルする。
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

enum KSyntaxType { case php }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number, tag, variable }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case module, `class`, method, heading }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["__CLASS__", "__DIR__", "__FILE__", "__FUNCTION__", "__LINE__", "__METHOD__", "__NAMESPACE__", "__TRAIT__", "abstract", "and", "bool", "break", "case", "catch", "class", "clone", "const", "continue", "declare", "default", "die", "do", "echo", "else", "elseif", "empty", "enddeclare", "endfor", "endforeach", "endif", "endswitch", "endwhile", "enum", "eval", "exit", "extends", "false", "final", "finally", "float", "fn", "for", "foreach", "function", "global", "goto", "if", "implements", "include", "include_once", "instanceof", "insteadof", "int", "interface", "isset", "iterable", "list", "match", "mixed", "namespace", "never", "new", "null", "object", "or", "parent", "print", "private", "protected", "public", "readonly", "require", "require_once", "return", "self", "static", "string", "switch", "throw", "trait", "true", "try", "unset", "use", "var", "void", "while", "xor", "yield"].map { Array($0.utf8) }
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
struct KPhpScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("PHP scanning test failed")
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
        let template = KSyntaxParserPhp(storage: KTextStorage("<p><?= $name ?>!</p>"))
        checkLabels(template, ["tag:<p>", "keyword:<?=", "variable:$name", "keyword:?>", "tag:!</p>"],
                    "HTML and short echo tag")
        let xml = KSyntaxParserPhp(storage: KTextStorage("<?xml version='1.0'?>\n<?PHP echo 1; ?>"))
        checkLabels(xml, ["tag:<?", "tag:xml version='1.0'?>", "keyword:<?PHP", "keyword:echo", "number:1", "keyword:?>"],
                    "XML instruction and uppercase PHP tag")

        let structure = KSyntaxParserPhp(storage: KTextStorage("<?php\nnamespace Foo\\Bar;\nCLASS A {\n function &run($arg) {}\n // function Fake()\n}\ntrait T {}\ninterface I {}\nenum E {}"))
        check(outlineNames(structure) == ["Foo\\Bar", "A", "run", "T", "I", "E"], "Namespace and declaration outline")
        let outline = structure.outline(in: nil)
        check(outline.map { $0.kind } == [.module, .class, .method, .class, .class, .class], "Outline kinds")
        check(outline.map { $0.level } == [0, 0, 1, 0, 0, 0], "Outline depth")
        let context = structure.currentContext(at: structure.storage.lineRange(atLineIndex: 3).upperBound)
        check(context.outer == "A :: " && context.inner == "run", "Class and method context")

        let numbers = KSyntaxParserPhp(storage: KTextStorage("<?php $x=0xA_F+0B01+0o77+1.25e-3+1e_+2+0x日;"))
        checkLabels(numbers, ["keyword:<?php", "variable:$x", "number:0xA_F", "number:0B01",
                              "number:0o77", "number:1.25e-3", "number:1e_", "number:2", "number:0x"],
                    "Real ASCII numeric digits and legacy exponent rule")

        let fake = KSyntaxParserPhp(storage: KTextStorage("<?php cl日ss class na日espace namespace $日本"))
        checkLabels(fake, ["keyword:<?php", "keyword:class", "keyword:namespace", "variable:$日本"],
                    "No placeholder keyword")
        let unicode = KSyntaxParserPhp(storage: KTextStorage("<?php cl日ss Fake {} class 日本 { function 実行() {} }"))
        check(outlineNames(unicode) == ["日本", "実行"], "Actual Unicode outline and no fake declaration")
        let unicodeContext = unicode.currentContext(at: unicode.storage.count)
        check(unicodeContext.outer == "日本 :: " && unicodeContext.inner == "実行", "Original Unicode context")
        let custom = KSyntaxParserPhp(storage: KTextStorage("<?php 日本 日a"))
        custom.keywords = [Array("aa".utf8), Array("日本".utf8)]
        checkLabels(custom, ["keyword:<?php", "keyword:日本"], "Exact UTF-8 custom keyword")

        let words = KSyntaxParserPhp(storage: KTextStorage("$日本_2 $123 a\r\nb"))
        check(words.wordRange(at: 1) == 1..<5, "Unicode variable word")
        check(words.wordRange(at: 8) == nil, "Digit-start word")
        check(words.wordRange(at: 12) == 11..<12 && words.wordRange(at: 13) == 13..<14,
              "CRLF separates words")

        let strings = KSyntaxParserPhp(storage: KTextStorage("<?php\n/* open\nbody */ echo \"a\\\"b\";\n'one\ntwo'; `run\\`x`;\n# note\n// tail"))
        checkLabels(strings, ["keyword:<?php", "comment:/* open", "comment:body */", "keyword:echo",
                              "string:\"a\\\"b\"", "string:'one", "string:two'", "string:`run\\`x`",
                              "comment:# note", "comment:// tail"], "Comments and multiline escaped strings")

        let here = KSyntaxParserPhp(storage: KTextStorage("<?php\n$x=<<<END\nbody\n  END; echo 1;\n$y=<<<'DOC'\ntext\nDOC;\n$z=<<<\"LAST\"\ntext\nLAST;"))
        checkLabels(here, ["keyword:<?php", "variable:$x", "string:<<<END", "string:body", "string:  END",
                           "keyword:echo", "number:1", "variable:$y", "string:<<<'DOC'", "string:text", "string:DOC",
                           "variable:$z", "string:<<<\"LAST\"", "string:text", "string:LAST"], "Heredoc and nowdoc")
        let exactHere = KSyntaxParserPhp(storage: KTextStorage("<?php\n<<<日\n本; echo 1;\na; echo 2;\n日; echo 3;"))
        checkLabels(exactHere, ["keyword:<?php", "string:<<<日", "string:本; echo 1;", "string:a; echo 2;",
                                "string:日", "keyword:echo", "number:3"], "Exact Unicode heredoc terminator")
        let decomposed = KSyntaxParserPhp(storage: KTextStorage("<?php\n<<<é\ne\u{301}; echo 1;\né; echo 2;"))
        checkLabels(decomposed, ["keyword:<?php", "string:<<<é", "string:e\u{301}; echo 1;",
                                 "string:é", "keyword:echo", "number:2"], "Heredoc match does not normalize UTF-8")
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
                check(old.outline(in: clipped) == new.outline(in: clipped), "Clipped outline mismatch: \(String(reflecting: source))")
            }
        }
    }

    static func editTests() {
        let storage = KTextStorage("<html>\n<?php\nclass A {\n function Run() {}\n}\n$x=<<<END\nbody\nEND;\necho 1;\n?>")
        let old = KSyntaxParserPhpLegacy(storage: storage)
        let new = KSyntaxParserPhp(storage: storage)
        func verify() {
            compareParsers(old, new, source: storage.string(in: 0..<storage.count))
            let fresh = KSyntaxParserPhp(storage: storage)
            check(spans(new) == spans(fresh) && new.outline(in: nil) == fresh.outline(in: nil), "Fresh parser after edit")
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }
        verify()
        let insert = storage.lineRange(atLineIndex: 3).lowerBound
        edit(insert..<insert, "// extra\n")
        edit(insert..<(insert + 9), "")
        let label = storage.lineRange(atLineIndex: 5).upperBound - 3
        edit(label..<(label + 3), "DOC")
        edit(label..<(label + 3), "END")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserPhpLegacy(storage: storage), KSyntaxParserPhp(storage: storage), source: source)
            count += 1
        }

        // 非ASCII誤認・CRLF・非ASCIIのコンテキストは個別試験で確認する。
        let alphabet = ["a", "1", "_", "$", " ", "<", ">", "?", "/", "*", "'", "\"", "`", "\\", "#", "\n"]
        func visit(_ prefix: String, remaining: Int) {
            verify("<?php " + prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "<?php ", "<p><?= ", "<?xml version='1.0'?><? ", "<?php /* open\n",
                        "<?php 'open\n", "<?php \"open\n", "<?php `open\n", "<?php <<<END\n",
                        "<?php class A {\n"]
        let values = ["A", "echo", "$name", "function Name() {}", "namespace Foo\\Bar", "CLASS T {}", "interface I {}",
                      "trait T {}", "enum E {}", "function &Run() {}", "function () {}", "0xA_F", "0b10_1", "0o77",
                      "1.25e-3", "1e+", "1e_", "0x", "\"a\\\"b\"", "'日'", "`raw`", "/* c */",
                      "// comment", "# comment", "<<<END", "<<<'END'", "<<<\"END\"", "  END;", "$日本", "?>"]
        let tails = ["", "\n", " ;", "\n?>html", "\nEND;\necho 1;", "\nfunction Next() {}"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in ["", "\n", "<?", "<?=1?>", "<?php\n\n", "<p><?= $name ?>!</p>",
                       "<?php\nnamespace Foo\\Bar;\nclass C {\n function &f() {}\n}",
                       "<?php\n/* open\n function Hidden() {}\n*/\nfunction Visible() {}",
                       "<?php\n<<<END\ntext\nEND; echo 1;",
                       "<?php\n<<<'DOC'\ntext\nDOC; ?>",
                       "<?php\n<<<\"DOC\"\ntext\nDOC;\n",
                       "<?php\n// ?>\nfunction F() {}",
                       "<?xml version='1.0'?>\n<?PHP echo 1; ?>"] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-8 PHP parser tests passed. (\(count) differential documents)")
    }
}
