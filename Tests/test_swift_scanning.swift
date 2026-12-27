// Swiftパーサーの走査API移行試験。
// 旧パーサーはクラス名をKSyntaxParserSwiftLegacyに変更してコンパイルする。
import Foundation

enum KDirection: Int {
    case forward = 1
    case backward = -1
}

protocol KTextStorageReadable: AnyObject {
    var count: Int { get }
    var characterSlice: ArraySlice<Character> { get }
    subscript(_ range: Range<Int>) -> ArraySlice<Character>? { get } // 旧パーサー比較用
    subscript(_ index: Int) -> Character? { get }
    func stringIfValid(in range: Range<Int>) -> String?
    func completionSnapshot() -> KCompletionSnapshot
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

    subscript(_ index: Int) -> Character? {
        guard index >= 0, index < count else { return nil }
        return _characters[index]
    }

    func stringIfValid(in range: Range<Int>) -> String? {
        guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
        return string(in: range)
    }

    func completionSnapshot() -> KCompletionSnapshot {
        KCompletionSnapshot(characters: characterSlice)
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

enum KSyntaxType { case swift }
enum KFunctionalColor: String, Equatable { case keyword, comment, string, number, variable, tag }
struct KAttributedSpan: Equatable {
    let range: Range<Int>
    let role: KFunctionalColor
}

struct KOutlineItem: Equatable {
    enum Kind: Equatable { case `class`, method, heading }
    let kind: Kind
    let nameRange: Range<Int>
    let level: Int
    let isSingleton: Bool
}

// UIを持たない基底クラス。行バッファの更新規則は現行のKSyntaxParserに準ずる。
class KSyntaxParser {
    let storage: KTextStorageReadable
    var keywords: [[UInt8]] = ["#Preview","#available","#colorLiteral","#column","#dsohandle","#else","#elseif","#endif","#error","#expect","#externalMacro","#file","#fileID","#fileLiteral","#filePath","#function","#if","#imageLiteral","#keyPath","#line","#require","#selector","#sourceLocation","#unavailable","#warning","@Binding","@Environment","@EnvironmentObject","@IBAction","@IBOutlet","@MainActor","@NSManaged","@Observable","@ObservationIgnored","@Published","@Sendable","@State","@Suite","@Test","@attached","@autoclosure","@available","@discardableResult","@escaping","@freestanding","@inlinable","@main","@nonobjc","@objc","@preconcurrency","@propertyWrapper","@resultBuilder","@retroactive","@testable","@usableFromInline","Any","Protocol","Self","Type","_","_modify","_read","actor","any","as","assignment","associatedtype","associativity","async","await","borrowing","break","case","catch","class","consume","consuming","continue","convenience","copy","default","defer","deinit","didSet","discard","distributed","do","dynamic","each","else","enum","extension","fallthrough","false","fileprivate","final","for","func","get","guard","higherThan","if","import","in","indirect","infix","init","inout","internal","is","isolated","lazy","left","let","lowerThan","macro","mutating","nil","none","nonisolated","nonmutating","open","operator","optional","override","package","postfix","precedence","precedencegroup","prefix","private","protocol","public","repeat","required","rethrows","return","right","self","sending","set","some","static","struct","subscript","super","switch","throw","throws","true","try","typealias","unchecked","unowned","unsafe","var","weak","where","while","willSet","yield","yielding"].map { Array($0.utf8) }
    private var _dirtyLineRange: Range<Int>?
    private var _lastHardLineCount = 0
    private var _pendingLineDelta = 0
    private var _pendingSpliceIndex = 0

    init(storage: KTextStorageReadable, type: KSyntaxType) { self.storage = storage }
    var lineCommentPrefix: String? { nil }
    var completionNeedsOriginalCharacters: Bool { false }
    func completionPrefixBytes(in range: Range<Int>) -> [UInt8]? {
        guard range.lowerBound >= 0, range.upperBound <= storage.count else { return nil }
        return KCompletionSnapshot.prefixBytes(storage.string(in: range), characterCount: range.count)
    }
    // 旧パーサーとの比較にのみ旧シグネチャを残す。
    func buildCompletionCatalog(bytes: [UInt8], minWordLength: Int, maxWordLength: Int,
                                originalCharacters: ArraySlice<Character>?) -> [[UInt8]] { [] }
    func buildCompletionCatalog(snapshot: KCompletionSnapshot, minWordLength: Int, maxWordLength: Int) -> [[UInt8]] {
        snapshot.defaultCatalog(minWordLength: minWordLength, maxWordLength: maxWordLength)
    }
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
struct KSwiftScanningTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if !condition() {
            FileHandle.standardError.write(Data("FAILED: \(message) (line \(line))\n".utf8))
            fatalError("Swift scanning test failed")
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
        let parser = KSyntaxParserSwift(storage: KTextStorage(source))
        let actual = labels(parser)
        check(actual == expected, "\(message): \(actual)")
    }

    static func explicitTests() {
        checkLabels("#!/usr/bin/swift\nlet x = 0x1.fp2\nlet y = 0b101_0\nlet z = 0o71\nlet t = 1_000.25e-3\nfoo.0.1",
                    ["comment:#!/usr/bin/swift", "keyword:let", "number:0x1.fp2", "keyword:let", "number:0b101_0",
                     "keyword:let", "number:0o71", "keyword:let", "number:1_000.25e-3", "number:0", "number:1"],
                    "Shebang, radices, floating point and tuple access")
        checkLabels("/* outer\n /* nested */ inner\n*/ return true",
                    ["comment:/* outer", "comment: /* nested */ inner", "comment:*/", "keyword:return", "keyword:true"],
                    "Nested block comments")
        checkLabels("let a = #\"raw \\#(12) tail\"#",
                    ["keyword:let", "string:#\"raw \\#(", "number:12", "string:) tail\"#"],
                    "Raw string interpolation")
        checkLabels("let a = \"\"\"\n日本 \\(12)\n\"\"\"; return true",
                    ["keyword:let", "string:\"\"\"", "string:日本 \\(", "number:12", "string:)", "string:\"\"\"",
                     "keyword:return", "keyword:true"],
                    "Multiline string interpolation")
        checkLabels("return /[a-z]\\(x\\)\\/b/\nlet r = ##/\n[a-z] # comment\n  /##; return true\nlet d = 12 / 3",
                    ["keyword:return", "string:/[a-z]\\(x\\)\\/b/", "keyword:let", "string:##/", "string:[a-z] # comment",
                     "string:  /##", "keyword:return", "keyword:true", "keyword:let", "number:12", "number:3"],
                    "Bare and extended regex, division")
        checkLabels("#if DEBUG\n@MainActor func run() { $0 }\n#endif",
                    ["tag:#if", "keyword:@MainActor", "keyword:func", "variable:$0", "tag:#endif"],
                    "Directives, attributes and implicit arguments")
        checkLabels("let x = 0x日abc\nlet y = 0x1日f\ncl日ss retrun return",
                    ["keyword:let", "number:0x", "keyword:let", "number:0x1", "keyword:return"],
                    "No false hex digits or keywords from non-ASCII")
        let structure = KSyntaxParserSwift(storage: KTextStorage("struct 日本 {\n  // MARK: - API\n  static func run() {\n    return\n  }\n}"))
        let items = structure.outline(in: nil)
        check(items.map { structure.storage.string(in: $0.nameRange) } == ["日本", "API", "run"],
              "Unicode container, MARK and method outline")
        check(items.map { $0.kind } == [.class, .heading, .method] && items.last?.isSingleton == true,
              "Outline kinds and static method")
        let context = structure.currentContext(at: structure.storage.lineRange(atLineIndex: 3).lowerBound + 4)
        check(context.outer == "日本" && context.inner == ".run()", "Method context")
        let word = KSyntaxParserSwift(storage: KTextStorage("@MainActor $12 #if `switch` 日本語"))
        check(word.wordRange(at: 0) == 0..<10 && word.wordRange(at: 11) == 11..<14,
              "Attribute and dollar identifier ranges")
        let unicode = word.wordRange(at: word.storage.count)
        check(unicode.map { word.storage.string(in: $0) } == "日本語", "Unicode identifier range")
        if let unicode {
            check(word.completionPrefixBytes(in: unicode) == nil, "Completion remains ASCII only")
        }
    }

    static func compareParsers(_ old: KSyntaxParser, _ new: KSyntaxParser, source: String) {
        let a = spans(old)
        let b = spans(new)
        check(a == b, "Coloring mismatch: \(String(reflecting: source)); old: \(a), new: \(b)")
        check(old.outline(in: nil) == new.outline(in: nil), "Outline mismatch: \(String(reflecting: source))")
        for index in 0...new.storage.count {
            let range = new.wordRange(at: index)
            check(old.wordRange(at: index) == range,
                  "Word range mismatch: \(String(reflecting: source)), \(index)")
            if let range {
                check(old.completionPrefixBytes(in: range) == new.completionPrefixBytes(in: range),
                      "Completion prefix mismatch")
            }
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
        let storage = new.storage
        let bytes = storage.skeletonString.bytes
        let original = storage.characterSlice
        check(old.buildCompletionCatalog(bytes: bytes, minWordLength: 2, maxWordLength: 32,
                                         originalCharacters: original)
              == new.buildCompletionCatalog(snapshot: storage.completionSnapshot(),
                                            minWordLength: 2, maxWordLength: 32), "Completion catalog mismatch")
    }

    static func editTests() {
        let storage = KTextStorage("struct A {\n  func run() {\n    /* outer\n    inner\n    */\n    return 1\n  }\n}" +
                                   String(repeating: "\n// gap", count: 128) +
                                   "\nstruct B {\n  func next() {}\n}")
        let old = KSyntaxParserSwiftLegacy(storage: storage)
        let new = KSyntaxParserSwift(storage: storage)
        func verify() {
            compareParsers(old, new, source: storage.string(in: 0..<storage.count))
            let fresh = KSyntaxParserSwift(storage: storage)
            check(spans(new) == spans(fresh) && new.outline(in: nil) == fresh.outline(in: nil), "Fresh parser after edit")
        }
        func edit(_ range: Range<Int>, _ text: String) {
            storage.replace(in: range, with: text)
            old.noteEdit(oldRange: range, newCount: text.count)
            new.noteEdit(oldRange: range, newCount: text.count)
            verify()
        }
        verify()
        let start = storage.lineRange(atLineIndex: 3).lowerBound
        edit(start..<start, "    // extra\n")
        edit(start..<(start + 13), "")
        let close = storage.lineRange(atLineIndex: 4).upperBound - 2
        edit(close..<(close + 2), "xx")
        edit(close..<(close + 2), "*/")
        let name = storage.lineRange(atLineIndex: storage.hardLineCount - 3).lowerBound + 7
        edit(name..<(name + 1), "日本")
    }

    static func differentialTests() -> Int {
        var count = 0
        func verify(_ source: String) {
            let storage = KTextStorage(source)
            compareParsers(KSyntaxParserSwiftLegacy(storage: storage), KSyntaxParserSwift(storage: storage), source: source)
            count += 1
        }
        // 実体照合による非ASCIIの誤認修正は個別試験で確認する。
        let alphabet = ["a", "1", "_", " ", "\t", "\"","/", "*", "[", "]", "(", ")", "\\", "#", "@", "$", "\n"]
        func visit(_ prefix: String, remaining: Int) {
            verify(prefix)
            if remaining == 0 { return }
            for token in alphabet { visit(prefix + token, remaining: remaining - 1) }
        }
        visit("", remaining: 3)

        let prefixes = ["", "struct A {\n  ", "func f(x: Int) {\n", "return ", "x = \"\"\"\n", "x = ##/\n",
                        "/* outer\n", "/* /* nested\n", "let s = #\"", "let s = \"", "#if DEBUG\n", "@available(iOS 16, *)\n"]
        let values = ["A", "return true", "static func run()", "func `class`() {}", "func +++(x: Int)", "extension A.B",
                      "actor Node", "0x1.fp2", "0b10_11", "0o71", "1_000.25e-3", "foo.0.1", "12 / 3",
                      "/[a-z]/", "/a\\/b/", "/a /", "/a/b", "##/a/#b/##", "/#",
                      "#\"x \\#(12)\"#", "##\"x \\##(true)\"##", "\"\"\"", "\"a\\\"b\"", "\"x \\(12)\"",
                      "*/", "/* inner */", "// MARK: - API", "@MainActor", "$12", "#endif"]
        let tails = ["", "\n", " // end", "\n}\n", "\n  /##; return nil", "\n\"\"\"\nclass Next"]
        for prefix in prefixes {
            for value in values {
                for tail in tails { verify(prefix + value + tail) }
            }
        }
        for source in ["", "\n", "struct 日本 {\n // MARK: - API\n static func run() {}\n}",
                       "let café = \"日本語\"\nfunc 実行() { return }",
                       "let a = #\"raw \\#(12) tail\"#", "return /[a-z]\\(x\\)\\/b/",
                       "let r = ##/\n[a-z]\n  /##; return true", "/* outer\n /* nested */\n */",
                       "@日本 $日本 #日本", "cl日ss return", "let e\u{301} = \"👩🏽‍💻\"", "func `class`() {}"] { verify(source) }
        return count
    }

    static func main() {
        explicitTests()
        editTests()
        let count = differentialTests()
        print("All Stage 2d-12 Swift parser tests passed. (\(count) differential documents)")
    }
}
