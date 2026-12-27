// TypeScriptパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserTypeScriptLegacyに変更してコンパイルする。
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

enum KSyntaxType { case typescript }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number }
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
    var keywords: [[UInt8]] = ["abstract","any","as","asserts","async","await","bigint","boolean","break","case","catch","class","const","continue","debugger","declare","default","delete","do","else","enum","export","extends","false","finally","for","from","function","get","if","implements","import","in","infer","instanceof","interface","is","keyof","let","module","namespace","never","new","null","number","object","of","package","private","protected","public","readonly","require","return","satisfies","set","static","string","super","switch","symbol","this","throw","true","try","type","typeof","undefined","unique","unknown","using","var","void","while","with","yield"].map { Array($0.utf8) }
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
struct KTypeScriptScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("TypeScript scanning test failed")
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

    static func checkLabels(_ source: String, _ expected: [String], _ message: String) {
        let actual = labels(KSyntaxParserTypeScript(storage: KTextStorage(source)))
        check(actual == expected, "\(message): \(actual)")
    }

    static func explicitTests() {
        checkLabels("#!/usr/bin/env node\nconst a = 0xFE_FFn\nlet b = 0b10_01n\nlet c = 0o71\nlet d = .5e-2\nlet e = 1_000n",
                    ["comment:#!/usr/bin/env node", "keyword:const", "number:0xFE_FFn",
                     "keyword:let", "number:0b10_01n", "keyword:let", "number:0o71",
                     "keyword:let", "number:.5e-2", "keyword:let", "number:1_000n"],
                    "Radices, decimal, bigint and shebang")
        checkLabels("let s = `x \\${skip} ${ {k: 12, v: true}.k } tail`",
                    ["keyword:let", "string:`x \\${skip} ${", "number:12", "keyword:true", "string:}", "string: tail`"],
                    "Escaped interpolation and brace depth")
        checkLabels("const t = `one\n${ /* open\ninside */ 42 }\ntail`;",
                    ["keyword:const", "string:`one", "string:${", "comment:/* open",
                     "comment:inside */", "number:42", "string:}", "string:tail`"],
                    "Multiline template and interpolation comment")
        checkLabels("let x = \"one\\\nnext\"; const y = 1",
                    ["keyword:let", "string:\"one\\", "string:next\"", "keyword:const", "number:1"],
                    "Continued quoted string")
        checkLabels("const s = \"a\\\"b\"; /* more\n* end */ return true",
                    ["keyword:const", "string:\"a\\\"b\"", "comment:/* more", "comment:* end */",
                     "keyword:return", "keyword:true"], "Escaped quote and block comment")
        checkLabels("const r = /[a/b]\\/[c]/gi; const d = 12 / 3",
                    ["keyword:const", "string:/[a/b]\\/[c]/gi", "keyword:const", "number:12", "number:3"],
                    "Regex escape, class, flags and division")

        // skeleton 上だけで成立するキーワード、16進数、regex flags の誤一致を排除する。
        checkLabels("cl日ss Hidden\nlet x = 0x日abc\nlet y = 0x1日f\nlet r = /x/日g",
                    ["keyword:let", "number:0x", "keyword:let", "number:0x1", "keyword:let", "string:/x/"],
                    "Exact ASCII matches")
        let falseDeclaration = KSyntaxParserTypeScript(storage: KTextStorage("cl日ss Hidden\nclass 日本"))
        check(falseDeclaration.outline(in: nil).map { falseDeclaration.storage.string(in: $0.nameRange) } == ["日本"],
              "No false declaration keyword")
        let structure = KSyntaxParserTypeScript(storage: KTextStorage("export class Container {\n  static run() {\n    return 1;\n  }\n}\nexport async function* fetchAll() {}\ninterface Thing {}\nnamespace NS {}\ntype Alias = number"))
        let items = structure.outline(in: nil)
        check(items.map { structure.storage.string(in: $0.nameRange) } == ["Container", "fetchAll", "Thing", "NS", "Alias"],
              "Outline modifiers and declaration names")
        check(items.map { $0.kind } == [.class, .method, .class, .module, .module], "Outline kinds")
        let context = structure.currentContext(at: structure.storage.lineRange(atLineIndex: 2).lowerBound + 4)
        check(context.outer == "Container" && context.inner == ".run()", "Static method context")
        let word = KSyntaxParserTypeScript(storage: KTextStorage("$foo日本_bar"))
        check(word.wordRange(at: 0) == nil && word.wordRange(at: 4) == 1..<10,
              "Existing word selection policy")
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
        let storage = KTextStorage("class A {\n  run() {\n    const t = `open\n${ /* comment\ninside */ 42 }\nend`\n    return t\n  }\n}")
        let old = KSyntaxParserTypeScriptLegacy(storage: storage)
        let new = KSyntaxParserTypeScript(storage: storage)
        func verify() {
            compareParsers(old, new, source: storage.string(in: 0..<storage.count))
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }
        verify()
        let start = storage.lineRange(atLineIndex: 4).lowerBound
        edit(start..<start, "extra\n")
        edit(start..<(start + 6), "")
        let close = storage.lineRange(atLineIndex: 4).lowerBound + 7
        edit(close..<(close + 2), "xx")
        edit(close..<(close + 2), "*/")
        edit(6..<7, "日本")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserTypeScriptLegacy(storage: storage), KSyntaxParserTypeScript(storage: storage), source: source)
            count += 1
        }
        // 非ASCIIの誤一致は個別試験で確認する。
        let alphabet = ["a", "1", "_", " ", "'", "\"", "/", "*", "`", "$", "{", "}", "[", "]", "\\", "\n"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "export class C {\n  ", "export async ", "let x = ", "/* open\n", "`open\n",
                        "`${\n", "`${ /* open\n", "`${ `nested\n", "\"open\\\n", "'open\\\n", "const z = /"]
        let values = ["A", "return true", "function* f()", "class Foo", "namespace M", "type Alias", "static run()",
                      "0xFF_FFn", "0b10_11n", "0o71", "1_000.25e-3", ".5e-2", "12 / 3",
                      "/[a/b]/gi", "/a\\/b/", "/[a\\]b]/", "/x/", "/* inner */", "*/", "// comment",
                      "'abc'", "\"a\\\"b\"", "`text`", "`${1}`", "`a\\${x}`", "`${ {n: 1}.n }`",
                      "`", "${", "}", "await value", "get name()"]
        let tails = ["", "\n", " // end", "\n}\n", "\n*/ return null", "\n}`\nclass Next"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in ["", "\n", "export class 日本 {\n static run() {}\n}",
                       "let café = \"日本語\"\nfunction 実行() { return }",
                       "const t = `one\n${ /* open\ninside */ 42 }\ntail`;",
                       "const r = /[a/b]\\/[c]/gi; const d = 12 / 3",
                       "let x = \"one\\\nnext\"; const y = 1", "let e\u{301} = \"👩🏽‍💻\"",
                       "interface Thing {}\nnamespace NS {}\ntype Alias = number",
                       "  static get name() { return \"x\" }"] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-13 TypeScript parser tests passed. (\(count) differential documents)")
    }
}
