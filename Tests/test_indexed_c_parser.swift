// 現行のCパーサーとlibkindstringの実走査APIを使用する着色試験。
// UI・配色設定・補完部分だけをスタブにする。
import Foundation

enum KDirection: Int {
    case forward = 1, backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    func lineIndex(at characterIndex: Int) -> Int
    func lineRange(atLineIndex lineIndex: Int) -> Range<Int>
    func ascii(at index: Int) -> UInt8?
    func find(_ needle: String, in range: Range<Int>, direction: KDirection) -> Range<Int>?
    func compare(_ range: Range<Int>, with string: String) -> Int?
    func scan(in range: Range<Int>, targets: [UInt8], escape: UInt8?) -> (index: Int, ascii: UInt8)?
    func skip(in range: Range<Int>, allowed: [UInt8], includeNonASCII: Bool, direction: KDirection) -> Range<Int>?
    func string(in range: Range<Int>) -> String
}

final class KTextStorage: KTextStorageReadable {
    private let _indexed: KIndexedString
    private var _newlines: [Int] = []

    init(_ source: String) {
        _indexed = try! KIndexedString(source)
        rebuildLineIndex()
    }

    var count: Int { _indexed.count }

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
}

enum KSyntaxType { case c }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

class KSyntaxParser {
    let storage: KTextStorageReadable
    private static let _cKeywords: [[UInt8]] = {
        let source = try! String(contentsOfFile: "Ganpi/Resources/Keywords/keyword_c.txt", encoding: .utf8)
        return source.split(whereSeparator: { $0.isNewline })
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
struct KIndexedCParserTests {
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        checks += 1
        precondition(condition(), "\(message) (line \(line))")
    }

    static func spans(_ parser: KSyntaxParser) -> [KAttributedSpan] {
        let storage = parser.storage
        var result: [KAttributedSpan] = []
        for line in 0...storage.lineIndex(at: storage.count) {
            result += parser.attributes(in: storage.lineRange(atLineIndex: line), tabWidth: 4)
        }
        return result
    }

    static func labels(_ parser: KSyntaxParser) -> [String] {
        spans(parser).map { span in
            "\(span.role.rawValue):\(parser.storage.string(in: span.range))"
        }
    }

    static func checkLabels(_ source: String, _ expected: [String]) {
        let actual = labels(KSyntaxParserC(storage: KTextStorage(source)))
        check(actual == expected, "\(String(reflecting: source)): \(actual) != \(expected)")
    }

    static func checkLines(_ lines: [String], _ expected: [String]) {
        checkLabels(lines.joined(separator: "\n"), expected)
    }

    static func ordinaryTests() {
        checkLabels("case c日se if日本 日本if 1日", ["keyword:case", "number:1"])
        checkLabels("a\u{301}uto auto K K", ["keyword:auto"])
        checkLabels("# include <stdio.h>", ["keyword:# include", "string:<stdio.h>"])
        checkLabels("#include日本 <foo>", ["keyword:#include日本"])
        checkLabels("/* comment */ #include <foo>", ["comment:/* comment */", "keyword:#include", "string:<foo>"])
        checkLabels("u8\"x\" L'a' U\"b\" u\"c\"", ["string:u8\"x\"", "string:L'a'", "string:U\"b\"", "string:u\"c\""])
        checkLabels("\"a\\\"b\" \"unterminated", ["string:\"a\\\"b\"", "string:\"unterminated"])
        checkLabels("0x1p-2 .5 1'000 2e+5", ["number:0x1p-2", "number:.5", "number:1'000", "number:2e+5"])
        checkLabels("1'日'", ["number:1", "string:'日'"])
        checkLabels("int\r\nif", ["keyword:int", "keyword:if"])
        checkLabels("/*x*/\u{301} end */ int", ["comment:/*x*/\u{301} end */", "keyword:int"])
        checkLines(["/* first", "", "second */ int x;"], ["comment:/* first", "comment:second */", "keyword:int"])
        checkLines(["\"unterminated", "int x;"], ["string:\"unterminated", "keyword:int"])
    }

    static func lineContinuationTests() {
        let slash = "\\"

        // 行末のバックスラッシュとLFを除外した論理行がコメントとなる。
        let comment = "// first " + slash
        checkLines([comment, "int hidden;", "int visible;"],
                   ["comment:" + comment, "comment:int hidden;", "keyword:int"])
        let double = "// first " + slash + slash
        checkLines([double, slash, "#include <hidden.h>", "int visible;"],
                   ["comment:" + double, "comment:" + slash, "comment:#include <hidden.h>", "keyword:int"])
        checkLines([comment + " ", "int visible;"], ["comment:" + comment + " ", "keyword:int"])

        // 継続した文字列、文字定数、引用符直前のエスケープの奇偶。
        let quoted = "\"left" + slash
        checkLines([quoted, "right\" int x;"], ["string:" + quoted, "string:right\"", "keyword:int"])
        let character = "L'a" + slash
        checkLines([character, "b' int x;"], ["string:" + character, "string:b'", "keyword:int"])

        let odd = "\"x" + slash + slash
        checkLines([odd, "\"y\" int x;"], ["string:" + odd, "string:\"y\"", "keyword:int"])
        checkLines([odd, slash, "\"y\" int x;"], ["string:" + odd, "string:" + slash, "string:\"y\"", "keyword:int"])
        let even = odd + slash
        checkLines([even, "\" int x;"], ["string:" + even, "string:\"", "keyword:int"])
        // 前行から持ち越したエスケープが次行の唯一のバックスラッシュを消費する。
        checkLines([odd, slash + slash, "\" int x;"],
                   ["string:" + odd, "string:" + slash + slash, "string:\"", "keyword:int"])

        // 行継続がブロックコメント終端の中にある場合。
        let block = "/* comment *" + slash
        checkLines([block, "/ int x;"], ["comment:" + block, "comment:/", "keyword:int"])
        checkLines(["/*" + slash, "/ int x;"], ["comment:/*" + slash, "comment:/ int x;"])

        // 指令中の文脈を次の物理行に維持する。
        checkLines(["#include " + slash, "<stdio.h>"], ["keyword:#include", "string:<stdio.h>"])
        checkLines(["#include <sys/" + slash, "types.h>"], ["keyword:#include", "string:<sys/" + slash, "string:types.h>"])
        checkLines(["# " + slash, "include <foo.h>"], ["keyword:# ", "keyword:include", "string:<foo.h>"])
        checkLabels("# /* gap */ include <foo.h>", ["keyword:# ", "comment:/* gap */", "keyword:include", "string:<foo.h>"])
        checkLines(["#include /* first", "second */ <foo.h>"],
                   ["keyword:#include", "comment:/* first", "comment:second */", "string:<foo.h>"])
        checkLines(["/* first", "second */ #include <foo.h>"],
                   ["comment:/* first", "comment:second */", "keyword:#include", "string:<foo.h>"])
        checkLines(["int x; /* first", "second */ #include <foo.h>"],
                   ["keyword:int", "comment:/* first", "comment:second */"])
        checkLines(["int value " + slash, "#include <hidden.h>", "#include <visible.h>"],
                   ["keyword:int", "keyword:#include", "string:<visible.h>"])
        checkLines(["#define F " + slash, "#include <hidden.h>", "#include <visible.h>"],
                   ["keyword:#define", "keyword:#include", "string:<visible.h>"])
        checkLines([slash, "#include <visible.h>"], ["keyword:#include", "string:<visible.h>"])
        checkLines(["#include <unterminated", "int visible;"], ["keyword:#include", "string:<unterminated", "keyword:int"])

        // 折り返し行だけを要求しても、前の行から引き継いだ着色範囲を切り詰める。
        let storage = KTextStorage([quoted, "right\" int x;"].joined(separator: "\n"))
        let parser = KSyntaxParserC(storage: storage)
        let start = storage.lineRange(atLineIndex: 1).lowerBound
        let range = (start + 1)..<(start + 4)
        check(parser.attributes(in: range, tabWidth: 4) == [KAttributedSpan(range: range, role: .string)],
              "Wrapped continued literal")
    }

    static func editingTests() {
        let slash = "\\"
        let first = "// comment " + slash
        let storage = KTextStorage([first, "int hidden;", "int visible;"].joined(separator: "\n"))
        let parser = KSyntaxParserC(storage: storage)
        check(labels(parser) == ["comment:" + first, "comment:int hidden;", "keyword:int"], "Initial continued comment")

        let location = storage.lineRange(atLineIndex: 0).upperBound - 1
        let removed = storage.replace(in: location..<(location + 1), with: "")
        parser.noteEdit(oldRange: removed.oldRange, newCount: removed.newRange.count)
        check(labels(parser) == ["comment:// comment ", "keyword:int", "keyword:int"], "Removing continuation")
        let inserted = storage.replace(in: location..<location, with: slash)
        parser.noteEdit(oldRange: inserted.oldRange, newCount: inserted.newRange.count)
        check(labels(parser) == ["comment:" + first, "comment:int hidden;", "keyword:int"], "Restoring continuation")

        // 編集後のキャッシュ状態を、毎回作り直したパーサーと比較する。
        let fragments = ["", "a", "int", "#include", "<x.h>", "/*", "*/", "//", "\"", "'", slash,
                         " ", "\n", slash + "\n", "日", "a\u{301}"]
        var random: UInt64 = 0x3b4a9912
        func next(_ bound: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Int((random >> 32) % UInt64(bound))
        }
        for _ in 0..<500 {
            let start = next(storage.count + 1)
            let end = start + next(min(5, storage.count - start) + 1)
            let replacement = fragments[next(fragments.count)]
            let edit = storage.replace(in: start..<end, with: replacement)
            parser.noteEdit(oldRange: edit.oldRange, newCount: edit.newRange.count)

            // 末尾の行を先に要求する場合も状態が正しいこと。
            let last = storage.lineIndex(at: storage.count)
            _ = parser.attributes(in: storage.lineRange(atLineIndex: last), tabWidth: 4)
            let fresh = KSyntaxParserC(storage: storage)
            check(spans(parser) == spans(fresh), "Cached lexical state after edit")
        }
    }

    static func main() {
        ordinaryTests()
        lineContinuationTests()
        editingTests()
        print("All indexed C parser tests passed. (\(checks) checks)")
    }
}
