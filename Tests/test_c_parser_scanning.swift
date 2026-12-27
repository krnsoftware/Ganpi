// KSyntaxParserCの走査API移行試験。
// 旧パーサーのクラス名をKSyntaxParserCLegacyに変更したソースとともにコンパイルする。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var skeletonString: KSkeletonString { get } // 旧パーサーとの比較試験にのみ使用。
    subscript(index: Int) -> Character? { get }
    subscript(range: Range<Int>) -> ArraySlice<Character>? { get }

    func lineIndex(at characterIndex: Int) -> Int
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int>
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

    var newlineIndices: [Int] {
        _characters.indices.filter { _characters[$0] == "\n" }
    }

    init(_ string: String) {
        replace(in: 0..<0, with: string)
    }

    func replace(in range: Range<Int>, with string: String) {
        let characters = Array(string)
        _characters.replaceSubrange(range, with: characters)
        skeletonString.replaceCharacters(range, with: characters)
    }

    subscript(index: Int) -> Character? {
        guard index >= 0, index < count else { return nil }
        return _characters[index]
    }

    subscript(range: Range<Int>) -> ArraySlice<Character>? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return _characters[range]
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
}

// UIや補完を持たない基底クラス。着色範囲・役割だけを検証する。
enum KSyntaxType { case c }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

class KSyntaxParser {
    let storage: KTextStorageReadable
    private static let _cKeywords: [[UInt8]] = {
        let string = try! String(contentsOfFile: "Ganpi/Resources/Keywords/keyword_c.txt", encoding: .utf8)
        return string.split(whereSeparator: { $0.isNewline })
            .map { Array($0.utf8) }
            .sorted { $0.lexicographicallyPrecedes($1) }
    }()
    var keywords: [[UInt8]] { Self._cKeywords }

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
    func noteEdit(oldRange: Range<Int>, newCount: Int) {}
    func ensureUpToDate(for range: Range<Int>) {}
    func consumeRescanPlan(for range: Range<Int>) -> (startLine: Int, minLine: Int, spliceIndex: Int, lineDelta: Int) {
        (0, 0, 0, 0)
    }
    func attributes(in range: Range<Int>, tabWidth: Int) -> [KAttributedSpan] { [] }
    func makeSpan(range: Range<Int>, role: KFunctionalColor) -> KAttributedSpan {
        KAttributedSpan(range: range, role: role)
    }
}

@main
struct KCParserScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        precondition(condition(), "\(message) (line \(line))")
    }

    static func spans(_ parser: KSyntaxParser) -> [KAttributedSpan] {
        let storage = parser.storage
        let lastLine = storage.lineIndex(at: storage.count)
        var result: [KAttributedSpan] = []
        for line in 0...lastLine {
            result += parser.attributes(in: storage.lineRange(atLineIndex: line), tabWidth: 4)
        }
        return result
    }

    static func labels(_ parser: KSyntaxParser) -> [String] {
        spans(parser).map { span in
            "\(span.role.rawValue):\(String(parser.storage[span.range]!))"
        }
    }

    static func checkLabels(_ string: String, _ expected: [String]) {
        let parser = KSyntaxParserC(storage: KTextStorage(string))
        let actual = labels(parser)
        check(actual == expected, "\(String(reflecting: string)): \(actual) != \(expected)")
    }

    static func explicitTests() {
        checkLabels("case c日se if日本 日本if 1日", ["keyword:case", "number:1"])
        checkLabels("a\u{301}uto auto K K", ["keyword:auto"])
        checkLabels("# include <stdio.h>", ["keyword:# include", "string:<stdio.h>"])
        checkLabels("#include日本 <foo>", ["keyword:#include日本"])
        checkLabels("/* comment */ #include <foo>", ["comment:/* comment */", "keyword:#include", "string:<foo>"])
        checkLabels("int a; // comment\n/* comment\nint ignored;\n*/ int b;",
                    ["keyword:int", "comment:// comment", "comment:/* comment",
                     "comment:int ignored;", "comment:*/", "keyword:int"])
        checkLabels("u8\"x\" L'a' U\"b\" u\"c\"", ["string:u8\"x\"", "string:L'a'", "string:U\"b\"", "string:u\"c\""])
        checkLabels("\"a\\\"b\" \"unterminated", ["string:\"a\\\"b\"", "string:\"unterminated"])
        checkLabels("0x1p-2 .5 1'000 2e+5", ["number:0x1p-2", "number:.5", "number:1'000", "number:2e+5"])
        // 非ASCII代替値を桁区切り後の識別子文字と誤認しない。
        checkLabels("1'日'", ["number:1", "string:'日'"])
        // CRLFは非ASCII識別子として扱わない（通常の文書ではLFに正規化済み）。
        checkLabels("int\r\nif", ["keyword:int", "keyword:if"])
        // 末尾の引用符とコメント終端の一部が結合文字である場合。
        checkLabels("/*x*/\u{301} end */ int", ["comment:/*x*/\u{301} end */", "keyword:int"])

        let storage = KTextStorage("/* abc\nint b;\n*/ int c;\n")
        let parser = KSyntaxParserC(storage: storage)
        check(labels(parser) == ["comment:/* abc", "comment:int b;", "comment:*/", "keyword:int"], "multiline state")

        // 行頭を変更した場合、以後の行のコメント状態を再計算する。
        storage.replace(in: 0..<2, with: "  ")
        parser.noteEdit(oldRange: 0..<2, newCount: 2)
        check(spans(parser) == spans(KSyntaxParserC(storage: storage)), "state after comment opener edit")
        check(labels(parser) == ["keyword:int", "keyword:int"], "comment removed")

        // 改行の増加を伴う再編集と、部分表示時の着色範囲の切り詰め。
        storage.replace(in: 0..<2, with: "/*\n")
        parser.noteEdit(oldRange: 0..<2, newCount: 3)
        check(spans(parser) == spans(KSyntaxParserC(storage: storage)), "state after newline insertion")
        let wrapped = KSyntaxParserC(storage: KTextStorage("int a; /* abc */"))
        check(wrapped.attributes(in: 11..<14, tabWidth: 4) ==
              [KAttributedSpan(range: 11..<14, role: .comment)], "wrapped comment range")
    }

    static func differentialTests() -> Int {
        var cases = 0

        func verify(_ string: String) {
            let storage = KTextStorage(string)
            let previous = KSyntaxParserCLegacy(storage: storage)
            let current = KSyntaxParserC(storage: storage)
            let expected = spans(previous)
            let actual = spans(current)
            check(actual == expected, "Differential mismatch: \(String(reflecting: string)); \(actual) != \(expected)")
            cases += 1
        }

        func visit(_ prefix: String, alphabet: [String], remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet {
                visit(prefix + token, alphabet: alphabet, remaining: remaining - 1)
            }
        }

        visit("", alphabet: ["a", "if", "case", "1", "e", "+", "'", "\"", "\\", "/", "*", " ", "#", "<", ">", "\n"], remaining: 3)
        // 意図的な変更である非ASCII直前の桁区切りと、CRLFは新旧同値比較の対象外。
        visit("", alphabet: ["a", "if", "case", "1", "日", "a\u{301}", "K", "/", "*", " ", "\n"], remaining: 3)
        for sample in [
            "#include <a.h>\n#include_next \"b.h\"",
            "int sample = 0xA.5p-2; // comment",
            "/* first\nsecond\n*/ #include <a.h>",
            "case c日se if日本 日本if 1日",
            "u8\"日本語\" L'a' \"a\\\"b\"",
            "/* unterminated\n\nint x;",
            "a\u{301}uto auto K K"
        ] {
            verify(sample)
        }
        return cases
    }

    static func main() {
        explicitTests()
        let cases = differentialTests()
        print("All Stage 2c C parser tests passed. (\(cases) differential documents)")
    }
}
