// 現行のCパーサーとlibkindstringの実走査APIを使用する着色試験。
// UI・配色設定・補完部分だけをスタブにする。
import Foundation

enum KDirection: Int {
    case forward = 1, backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var hardLineCount: Int { get }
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

enum KSyntaxType { case c }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number }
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
    func outline(in range: Range<Int>?) -> [KOutlineItem] { [] }
    func currentContext(at index: Int) -> (outer: String?, inner: String?) { (nil, nil) }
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
            let cachedItems = parser.outline(in: nil)
            let freshItems = fresh.outline(in: nil)
            check(cachedItems.map { $0.nameRange } == freshItems.map { $0.nameRange } &&
                  cachedItems.map { $0.kind } == freshItems.map { $0.kind },
                  "Cached outline after edit")
            let caret = next(storage.count + 1)
            let cached = parser.currentContext(at: caret)
            let expected = fresh.currentContext(at: caret)
            check(cached.outer == expected.outer && cached.inner == expected.inner,
                  "Cached function context after edit")
        }
    }

    static func names(_ parser: KSyntaxParser, in range: Range<Int>? = nil,
                      kind: KOutlineItem.Kind? = nil) -> [String] {
        parser.outline(in: range).filter { item in
            kind.map { item.kind == $0 } ?? true
        }.map { parser.storage.string(in: $0.nameRange) }
    }

    static func locate(_ text: String, in storage: KTextStorageReadable) -> Range<Int> {
        guard let range = storage.find(text, in: 0..<storage.count, direction: .forward) else {
            fatalError("Missing test marker: " + text)
        }
        return range
    }

    static func checkContext(_ parser: KSyntaxParser, at marker: String, name: String?) {
        let index = locate(marker, in: parser.storage).lowerBound
        let context = parser.currentContext(at: index)
        check(context.outer == nil && context.inner == name, "Function context at " + marker)
    }

    static func functionTests() {
        let source = [
            "#define DECLARE(name) \\",
            "    int name(void) { return 0; }",
            "#define BRACES { }",
            "typedef int signature(int);",
            "typedef int (*callback)(int);",
            "int prototype(void (*parameter)(int));",
            "int (*global_callback)(int);",
            "struct record { int field; };",
            "enum Color { RED, BLUE };",
            "static int array[] = { 1, 2 };",
            "int value = call(0);",
            "static const char *",
            "first(int x, void (*callback)(int))",
            "{",
            "    const char *s = \"} ignored {\";",
            "    // } ignored",
            "    if (x) { /* inner_first */ callback(x); }",
            "    return s;",
            "}",
            "/* outside_first */",
            "__attribute__((unused)) int",
            "second(void) __attribute__((noinline)) { /* inner_second */ return 0; }",
            "[[maybe_unused]] static int third(void) { /* inner_third */ return 0; }",
            "int annotated(void) [[maybe_unused]] { /* inner_annotated */ return 0; }",
            "int FILE(void) { return 0; }",
            "int last(void) { /* inner_last */"
        ].joined(separator: "\n")
        let storage = KTextStorage(source)
        let parser = KSyntaxParserC(storage: storage)
        // アウトラインを生成する前にも、必要な位置まで構造を解析できる。
        checkContext(parser, at: "inner_first", name: "first()")
        checkContext(parser, at: "first(int", name: nil)
        checkContext(parser, at: "outside_first", name: nil)
        checkContext(parser, at: "inner_second", name: "second()")
        checkContext(parser, at: "inner_third", name: "third()")
        checkContext(parser, at: "inner_annotated", name: "annotated()")
        checkContext(parser, at: "inner_last", name: "last()")
        check(parser.currentContext(at: storage.count).inner == "last()", "Unfinished function at EOF")
        check(names(parser, kind: .method) == ["first", "second", "third", "annotated", "FILE", "last"],
              "Function definitions only; not declarations, macros or initializers")
        let items = parser.outline(in: nil).filter { $0.kind == .method }
        check(items.allSatisfy { $0.kind == .method && $0.level == 0 && !$0.isSingleton },
              "Top-level function outline items")
        check(names(parser, in: items[1].nameRange) == ["second"], "Range-filtered outline")
        check(names(parser, in: 0..<0).isEmpty, "Empty outline range")

        let empty = KSyntaxParserC(storage: KTextStorage(""))
        check(names(empty).isEmpty && empty.currentContext(at: 0).inner == nil, "Empty document")
        check(parser.currentContext(at: -1).inner == nil &&
              parser.currentContext(at: storage.count + 1).inner == nil, "Invalid context position")
    }

    static func functionCacheTests() {
        // 関数名と本体が128行のキャッシュ境界をまたぐ文書。
        let lines = Array(repeating: "// filler", count: 127) + [
            "int across(",
            "    int x)",
            "{",
            "    /* body_across */ return x;",
            "}",
            "int tail(void) { /* body_tail */ return 0; }"
        ]
        let storage = KTextStorage(lines.joined(separator: "\n"))
        let parser = KSyntaxParserC(storage: storage)
        checkContext(parser, at: "body_across", name: "across()")
        check(names(parser) == ["across", "tail"], "Outline across cache boundary")
        checkContext(parser, at: "body_tail", name: "tail()")

        // 名前が前の区画にある場合も、編集前の範囲を残さない。
        let rename = storage.replace(in: locate("across", in: storage), with: "renamed")
        parser.noteEdit(oldRange: rename.oldRange, newCount: rename.newRange.count)
        check(names(parser) == ["renamed", "tail"], "Rename across cache boundary")
        checkContext(parser, at: "body_across", name: "renamed()")

        // 本体のある後方区画だけを変更し、宣言をプロトタイプにする。
        let open = locate("{", in: storage).lowerBound
        let close = locate("}", in: storage).upperBound
        let bodyEdit = storage.replace(in: open..<close, with: ";")
        parser.noteEdit(oldRange: bodyEdit.oldRange, newCount: bodyEdit.newRange.count)
        check(names(parser) == ["tail"], "Prototype after editing function body")
        checkContext(parser, at: "body_tail", name: "tail()")
        check(names(parser) == names(KSyntaxParserC(storage: storage)), "Outline agrees with fresh parser")

        // 関数本体そのものが複数の区画にまたがる場合。
        let longLines = ["int longFunction(void) {"] +
            Array(repeating: "// filler", count: 260) +
            ["    /* long_body */ return 0;", "}", "/* after_long */"]
        let longStorage = KTextStorage(longLines.joined(separator: "\n"))
        let longParser = KSyntaxParserC(storage: longStorage)
        checkContext(longParser, at: "long_body", name: "longFunction()")
        checkContext(longParser, at: "after_long", name: nil)
        check(names(longParser) == ["longFunction"], "Function body across multiple blocks")
        let closing = locate("}", in: longStorage)
        check(longParser.currentContext(at: closing.lowerBound).inner == "longFunction()" &&
              longParser.currentContext(at: closing.upperBound).inner == nil,
              "Context ends after closing brace")
    }

    static func typeTests() {
        let source = [
            "struct Forward;",
            "union ForwardUnion;",
            "enum ForwardEnum;",
            "struct Named { int x; };",
            "union U { int x; double y; };",
            "enum E { A, B };",
            "typedef struct Tag { int x; } Alias;",
            "typedef struct Same { int x; } Same, *SamePtr;",
            "typedef struct { int x; } Anonymous;",
            "typedef struct Opaque Opaque;",
            "typedef unsigned long UInt, *UIntPtr, UIntArray[4];",
            "typedef UInt Next;",
            "typedef void (*Callback)(int, int);",
            "typedef int Func(int);",
            "typedef int (*Handlers[3])(int);",
            "typedef const UInt *const ConstPtr;",
            "typedef _Atomic(int) AtomicInt;",
            "typedef typeof(1) ExprType;",
            "struct __attribute__((packed)) Packed { int x; };",
            "struct [[deprecated]] Attributed { int x; };",
            "enum Fixed : unsigned char { C };",
            "typedef enum : unsigned int { D } EnumAlias;",
            "typedef int Annotated __attribute__((aligned(8))), *Another;",
            "#ifdef __cplusplus",
            "extern \"C\" {",
            "#endif",
            "typedef struct { int y; } Wrapped;",
            "int wrapped_func(void) { /* inside_wrapped */ return 0; }",
            "#ifdef __cplusplus",
            "}",
            "#endif",
            "int outside(void) { struct Local { int x; }; typedef int LocalAlias; return 0; }"
        ].joined(separator: "\n")
        let storage = KTextStorage(source)
        let parser = KSyntaxParserC(storage: storage)
        let expected = [
            "Named", "U", "E", "Tag", "Alias", "Same", "SamePtr", "Anonymous",
            "Opaque", "UInt", "UIntPtr", "UIntArray", "Next", "Callback", "Func",
            "Handlers", "ConstPtr", "AtomicInt", "ExprType", "Packed", "Attributed",
            "Fixed", "EnumAlias", "Annotated", "Another", "Wrapped"
        ]
        check(names(parser, kind: .class) == expected, "Types and typedef declarators")
        check(names(parser, kind: .method) == ["wrapped_func", "outside"], "Functions in C linkage block")
        let items = parser.outline(in: nil).filter { $0.kind == .class }
        check(items.allSatisfy { $0.level == 0 && !$0.isSingleton }, "Top-level type outline items")
        checkContext(parser, at: "int x;", name: nil)
        checkContext(parser, at: "inside_wrapped", name: "wrapped_func()")
        checkContext(parser, at: "struct Local", name: "outside()")
        check(names(parser, in: locate("Anonymous", in: storage)) == ["Anonymous"], "Range-filtered typedef")

        // 実際のlibkindstringのヘッダでもC++用リンケージ指定を透過する。
        let header = try! String(contentsOfFile: "Ganpi/Libraries/libkindstring/include/kindstring.h",
                                 encoding: .utf8)
        let headerParser = KSyntaxParserC(storage: KTextStorage(header))
        check(names(headerParser, kind: .class) == [
            "kindstring", "kindstring_range", "kindstring_utf8", "kindstring_utf8_buffer",
            "kindstring_status", "kindstring_direction", "kindstring_edit_result", "kindstring_scan_result"
        ], "libkindstring header types")
        check(names(headerParser, kind: .method).isEmpty, "libkindstring prototypes are not definitions")
    }

    static func typeCacheTests() {
        // タグと別名を別々のキャッシュ区画に置く。
        let lines = ["typedef struct Same {"] +
            Array(repeating: "    // filler", count: 130) +
            ["    int member;", "} Same, *Other;", "int f(void) { /* body_f */ return 0; }"]
        let storage = KTextStorage(lines.joined(separator: "\n"))
        let parser = KSyntaxParserC(storage: storage)
        check(names(parser, kind: .class) == ["Same", "Other"], "Deduplicate tag and alias across blocks")
        checkContext(parser, at: "body_f", name: "f()")

        let alias = locate("Same,", in: storage)
        let edit = storage.replace(in: alias.lowerBound..<(alias.upperBound - 1), with: "Alias")
        parser.noteEdit(oldRange: edit.oldRange, newCount: edit.newRange.count)
        check(names(parser, kind: .class) == ["Same", "Alias", "Other"], "Rename alias in later block")

        let tag = storage.replace(in: locate("Same", in: storage), with: "Different")
        parser.noteEdit(oldRange: tag.oldRange, newCount: tag.newRange.count)
        check(names(parser, kind: .class) == ["Different", "Alias", "Other"], "Rename tag in earlier block")
        check(names(parser) == names(KSyntaxParserC(storage: storage)), "Type outline agrees with fresh parser")
        checkContext(parser, at: "body_f", name: "f()")
    }

    static func main() {
        ordinaryTests()
        lineContinuationTests()
        editingTests()
        functionTests()
        functionCacheTests()
        typeTests()
        typeCacheTests()
        print("All indexed C parser tests passed. (\(checks) checks)")
    }
}
